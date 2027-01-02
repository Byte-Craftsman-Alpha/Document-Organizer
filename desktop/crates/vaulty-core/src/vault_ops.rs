use crate::crypto_store::EncryptedVaultStore;
use crate::drive::DriveClient;
use crate::models::{
    now_iso, sanitize_filename, AccountState, Document, DocumentPreview, FileKind, RenewalAlert,
    SavedSearch, SearchFilter, StorageInfo, TransferHistoryEntry, VaultError, VaultPreferences,
    VaultResult,
};
use crate::oauth::{refresh_access_token, SavedTokens};
use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine;
use rand::RngCore;
use serde_json::json;
use std::collections::HashMap;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use uuid::Uuid;

const GLOBAL_OWNER: &str = "__vaulty_global__";
const LOCAL_OWNER: &str = "local-private-vault";
const MAX_UPLOAD_BYTES: u64 = 50 * 1024 * 1024;
const PREVIEW_INLINE_BYTES: u64 = 16 * 1024 * 1024;

pub struct VaultService {
    pub store: EncryptedVaultStore,
    pub drive: DriveClient,
    inner: Mutex<InnerState>,
}

struct InnerState {
    account: AccountState,
    tokens: Option<SavedTokens>,
    docs: Vec<Document>,
    prefs: VaultPreferences,
    offline: bool,
}

impl VaultService {
    pub fn open(data_dir: PathBuf) -> VaultResult<Self> {
        let store = EncryptedVaultStore::open(data_dir)?;
        let mut prefs: VaultPreferences = store
            .get_json(GLOBAL_OWNER, "prefs")
            .unwrap_or_default();
        if prefs.device_name.trim().is_empty() {
            prefs.device_name = crate::models::hostname_fallback();
        }
        let pin_hash: Option<String> = store.get_json(GLOBAL_OWNER, "lock_pin");
        let lock_enabled = pin_hash.is_some();

        let saved_mode: Option<String> = store.get_json(GLOBAL_OWNER, "session_mode");
        let saved_tokens: Option<SavedTokens> = store.get_json(GLOBAL_OWNER, "google_tokens");

        let (account, tokens, docs) = match (saved_mode.as_deref(), saved_tokens) {
            (Some("google"), Some(tok)) => {
                let owner = tok.account_id.clone();
                let cached_docs: Vec<Document> =
                    store.get_json(&owner, "index").unwrap_or_default();
                let acc = AccountState {
                    mode: "google".into(),
                    id: Some(owner),
                    name: tok.name.clone(),
                    email: Some(tok.email.clone()),
                    picture: tok.picture.clone(),
                    drive_ready: true,
                    offline: false,
                    lock_enabled,
                    locked: lock_enabled,
                    error: None,
                };
                (acc, Some(tok), cached_docs)
            }
            (Some("local"), _) => {
                let cached_docs: Vec<Document> =
                    store.get_json(LOCAL_OWNER, "index").unwrap_or_default();
                let acc = AccountState {
                    mode: "local".into(),
                    id: Some(LOCAL_OWNER.into()),
                    name: Some("Private Local Vault".into()),
                    email: None,
                    picture: None,
                    drive_ready: false,
                    offline: true,
                    lock_enabled,
                    locked: lock_enabled,
                    error: None,
                };
                (acc, None, cached_docs)
            }
            _ => (
                AccountState {
                    lock_enabled,
                    locked: false,
                    ..Default::default()
                },
                None,
                Vec::new(),
            ),
        };

        Ok(Self {
            store,
            drive: DriveClient::new(),
            inner: Mutex::new(InnerState {
                account,
                tokens,
                docs,
                prefs,
                offline: saved_mode.as_deref() == Some("local"),
            }),
        })
    }

    pub fn account_state(&self) -> AccountState {
        self.inner.lock().unwrap().account.clone()
    }

    pub fn preferences(&self) -> VaultPreferences {
        self.inner.lock().unwrap().prefs.clone()
    }

    pub fn save_preferences(&self, mut prefs: VaultPreferences) -> VaultResult<VaultPreferences> {
        if prefs.device_name.trim().is_empty() {
            prefs.device_name = crate::models::hostname_fallback();
        }
        if ![7, 14, 30].contains(&prefs.reminder_days) {
            prefs.reminder_days = 30;
        }
        self.store.put_json(GLOBAL_OWNER, "prefs", &prefs)?;
        let owner = {
            let mut g = self.inner.lock().unwrap();
            g.prefs = prefs.clone();
            if g.account.mode == "google" {
                g.account.id.clone()
            } else {
                None
            }
        };
        if let Some(_owner) = owner {
            if let Ok(token) = self.valid_access_token() {
                let data = json!({
                    "theme": prefs.theme,
                    "biometric": prefs.biometric,
                    "reminderDays": prefs.reminder_days,
                    "noticeSeen": prefs.notice_seen,
                    "remindersEnabled": prefs.reminders_enabled,
                });
                if let Ok(existing) = self.drive.list(&token, Some("preferences")) {
                    if let Some(first) = existing.first() {
                        if let Some(rid) = first.get("id").and_then(|v| v.as_str()) {
                            let ver = first.get("version").and_then(|v| v.as_str());
                            let _ = self.drive.patch(&token, rid, ver, &json!({
                                "description": serde_json::to_string(&data).unwrap_or_default()
                            }));
                        }
                    } else {
                        let _ = self.drive.create_json(&token, "vaulty.preferences.json", "preferences", &data);
                    }
                }
            }
        }
        Ok(prefs)
    }

    pub fn complete_google_login(&self, tokens: SavedTokens) -> VaultResult<AccountState> {
        let owner = tokens.account_id.clone();
        self.store.put_json(GLOBAL_OWNER, "google_tokens", &tokens)?;
        self.store.put_json(GLOBAL_OWNER, "session_mode", &"google".to_string())?;
        let lock_enabled = self.store.get_json::<String>(GLOBAL_OWNER, "lock_pin").is_some();
        let cached_docs: Vec<Document> = self.store.get_json(&owner, "index").unwrap_or_default();
        let acc = AccountState {
            mode: "google".into(),
            id: Some(owner),
            name: tokens.name.clone(),
            email: Some(tokens.email.clone()),
            picture: tokens.picture.clone(),
            drive_ready: true,
            offline: false,
            lock_enabled,
            locked: false,
            error: None,
        };
        {
            let mut g = self.inner.lock().unwrap();
            g.prefs.google_client_id = tokens.client_id.clone();
            g.prefs.google_client_secret = tokens.client_secret.clone();
            let _ = self.store.put_json(GLOBAL_OWNER, "prefs", &g.prefs);
            g.account = acc.clone();
            g.tokens = Some(tokens);
            g.docs = cached_docs;
            g.offline = false;
        }
        let _ = self.refresh_documents();
        Ok(self.account_state())
    }

    pub fn open_local_vault(&self) -> VaultResult<AccountState> {
        self.store.put_json(GLOBAL_OWNER, "session_mode", &"local".to_string())?;
        let lock_enabled = self.store.get_json::<String>(GLOBAL_OWNER, "lock_pin").is_some();
        let cached_docs: Vec<Document> = self.store.get_json(LOCAL_OWNER, "index").unwrap_or_default();
        let acc = AccountState {
            mode: "local".into(),
            id: Some(LOCAL_OWNER.into()),
            name: Some("Private Local Vault".into()),
            email: None,
            picture: None,
            drive_ready: false,
            offline: true,
            lock_enabled,
            locked: false,
            error: None,
        };
        let mut g = self.inner.lock().unwrap();
        g.account = acc.clone();
        g.tokens = None;
        g.docs = cached_docs;
        g.offline = true;
        Ok(acc)
    }

    pub fn sign_out(&self, clear_local: bool) -> VaultResult<AccountState> {
        let prev_owner = {
            let mut g = self.inner.lock().unwrap();
            let o = g.account.id.clone();
            let lock_enabled = g.account.lock_enabled;
            g.account = AccountState {
                lock_enabled,
                locked: false,
                ..Default::default()
            };
            g.tokens = None;
            g.docs.clear();
            g.offline = false;
            o
        };
        self.store.remove(GLOBAL_OWNER, "google_tokens");
        self.store.remove(GLOBAL_OWNER, "session_mode");
        if clear_local {
            if let Some(o) = prev_owner {
                self.store.clear_owner(&o);
            }
        }
        Ok(self.account_state())
    }

    pub fn set_app_lock(&self, pin: Option<String>) -> VaultResult<AccountState> {
        match pin {
            Some(p) if p.trim().len() >= 4 => {
                let mut salt = [0u8; 16];
                rand::thread_rng().fill_bytes(&mut salt);
                let hashed = EncryptedVaultStore::hash_pin(p.trim(), &salt);
                self.store.put_json(GLOBAL_OWNER, "lock_pin", &hashed)?;
                let mut g = self.inner.lock().unwrap();
                g.account.lock_enabled = true;
                g.account.locked = false;
                g.prefs.biometric = true;
                let _ = self.store.put_json(GLOBAL_OWNER, "prefs", &g.prefs);
            }
            Some(_) => {
                return Err(VaultError::Message("PIN/passphrase must be at least 4 characters.".into()));
            }
            None => {
                self.store.remove(GLOBAL_OWNER, "lock_pin");
                let mut g = self.inner.lock().unwrap();
                g.account.lock_enabled = false;
                g.account.locked = false;
                g.prefs.biometric = false;
                let _ = self.store.put_json(GLOBAL_OWNER, "prefs", &g.prefs);
            }
        }
        Ok(self.account_state())
    }

    pub fn unlock(&self, pin: &str) -> VaultResult<bool> {
        let Some(stored) = self.store.get_json::<String>(GLOBAL_OWNER, "lock_pin") else {
            return Ok(true);
        };
        let ok = EncryptedVaultStore::verify_pin(pin.trim(), &stored);
        if ok {
            self.inner.lock().unwrap().account.locked = false;
        }
        Ok(ok)
    }

    fn current_owner(&self) -> VaultResult<String> {
        self.inner
            .lock()
            .unwrap()
            .account
            .id
            .clone()
            .ok_or_else(|| VaultError::Auth("Sign in or open Private Local Vault first.".into()))
    }

    fn is_google_mode(&self) -> bool {
        self.inner.lock().unwrap().account.mode == "google"
    }

    pub fn valid_access_token(&self) -> VaultResult<String> {
        let saved = self
            .inner
            .lock()
            .unwrap()
            .tokens
            .clone()
            .ok_or(VaultError::Offline)?;
        let now = chrono::Utc::now().timestamp();
        if now < saved.expires_at_epoch_secs {
            return Ok(saved.access_token);
        }
        match refresh_access_token(&saved) {
            Ok(updated) => {
                self.store.put_json(GLOBAL_OWNER, "google_tokens", &updated)?;
                self.inner.lock().unwrap().tokens = Some(updated.clone());
                self.inner.lock().unwrap().account.offline = false;
                self.inner.lock().unwrap().account.error = None;
                Ok(updated.access_token)
            }
            Err(VaultError::Auth(msg)) => {
                let mut g = self.inner.lock().unwrap();
                g.account.drive_ready = false;
                g.account.error = Some(msg.clone());
                Err(VaultError::Auth(msg))
            }
            Err(_) => {
                self.inner.lock().unwrap().account.offline = true;
                Err(VaultError::Offline)
            }
        }
    }

    pub fn refresh_documents(&self) -> VaultResult<Vec<Document>> {
        let owner = self.current_owner()?;
        if !self.is_google_mode() {
            let mut docs: Vec<Document> = self.store.get_json(&owner, "index").unwrap_or_default();
            for d in &mut docs {
                d.cached_locally = self.store.read_bytes(&owner, &format!("file:{}", d.id)).is_some();
            }
            self.decorate_browsed(&owner, &mut docs);
            docs.sort_by(|a, b| b.uploaded_at.cmp(&a.uploaded_at));
            self.inner.lock().unwrap().docs = docs.clone();
            return Ok(docs);
        }

        match self.valid_access_token().and_then(|tok| self.drive.list(&tok, Some("document"))) {
            Ok(remote_files) => {
                let mut docs = Vec::new();
                for f in &remote_files {
                    if let Some(mut d) = DriveClient::doc_from_file(f) {
                        d.cached_locally = self.store.read_bytes(&owner, &format!("file:{}", d.id)).is_some();
                        docs.push(d);
                    }
                }
                self.decorate_browsed(&owner, &mut docs);
                docs.sort_by(|a, b| b.uploaded_at.cmp(&a.uploaded_at));
                self.store.put_json(&owner, "index", &docs)?;
                let mut g = self.inner.lock().unwrap();
                g.docs = docs.clone();
                g.offline = false;
                g.account.offline = false;
                g.account.error = None;
                Ok(docs)
            }
            Err(VaultError::Offline) => {
                let mut docs: Vec<Document> = self.store.get_json(&owner, "index").unwrap_or_default();
                for d in &mut docs {
                    d.cached_locally = self.store.read_bytes(&owner, &format!("file:{}", d.id)).is_some();
                }
                self.decorate_browsed(&owner, &mut docs);
                let mut g = self.inner.lock().unwrap();
                g.docs = docs.clone();
                g.offline = true;
                g.account.offline = true;
                Ok(docs)
            }
            Err(e) => Err(e),
        }
    }

    pub fn list_documents(&self) -> VaultResult<Vec<Document>> {
        let owner = self.current_owner()?;
        let mut docs = self.inner.lock().unwrap().docs.clone();
        if docs.is_empty() {
            docs = self.store.get_json(&owner, "index").unwrap_or_default();
            self.decorate_browsed(&owner, &mut docs);
            self.inner.lock().unwrap().docs = docs.clone();
        }
        Ok(docs)
    }

    fn decorate_browsed(&self, owner: &str, docs: &mut [Document]) {
        let map: HashMap<String, String> = self.store.get_json(owner, "browsed").unwrap_or_default();
        for d in docs {
            d.last_browsed_at = map.get(&d.id).cloned();
        }
    }

    pub fn upload_file(
        &self,
        path: &str,
        title: Option<String>,
        belongs_to: String,
        tags: Vec<String>,
        renewal_required: bool,
        expiry: Option<String>,
    ) -> VaultResult<Document> {
        let owner = self.current_owner()?;
        let src = Path::new(path);
        let meta = fs::metadata(src)?;
        if meta.len() > MAX_UPLOAD_BYTES {
            return Err(VaultError::Message(
                "Vault document upload limit is 50 MB. Use Direct Share for multi-GB files.".into(),
            ));
        }
        let bytes = fs::read(src)?;
        let kind = FileKind::detect(&bytes)?;
        let clean_title = title
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| {
                src.file_stem()
                    .and_then(|s| s.to_str())
                    .unwrap_or("Document")
                    .to_string()
            });
        let doc_id = Uuid::new_v4().to_string();
        let clean_tags: Vec<String> = tags
            .into_iter()
            .map(|t| t.trim().to_lowercase())
            .filter(|t| !t.is_empty())
            .collect();
        let mut doc = Document {
            schema: 1,
            id: doc_id.clone(),
            title: clean_title,
            belongs_to: if belongs_to.trim().is_empty() {
                self.account_state().name.unwrap_or_else(|| "Me".into())
            } else {
                belongs_to.trim().to_string()
            },
            kind,
            size_bytes: bytes.len() as u64,
            uploaded_at: now_iso(),
            modified_at: None,
            renewal_required,
            expiry: if renewal_required { expiry } else { None },
            tags: clean_tags,
            deleted_at: None,
            remote_id: None,
            version: Some("1".into()),
            cached_locally: true,
            last_browsed_at: None,
        };

        if self.is_google_mode() {
            let token = self.valid_access_token()?;
            let fname = format!("{}.{}", sanitize_filename(&doc.title), doc.kind.as_str());
            let drive_meta = json!({
                "name": fname,
                "parents": ["appDataFolder"],
                "description": serde_json::to_string(&DriveClient::doc_to_description(&doc))?,
                "appProperties": { "vaultyApp": crate::drive::NAMESPACE, "kind": "document" },
            });
            let uploaded = self
                .drive
                .upload_resumable(&token, &drive_meta, &bytes, doc.kind.mime_type())?;
            doc.remote_id = uploaded.get("id").and_then(|v| v.as_str()).map(ToString::to_string);
            doc.version = uploaded.get("version").and_then(|v| v.as_str()).map(ToString::to_string);
        }

        // Encrypt & cache bytes locally for instant offline access.
        self.store.write_bytes(&owner, &format!("file:{doc_id}"), &bytes)?;
        let mut docs = self.list_documents()?;
        docs.insert(0, doc.clone());
        self.store.put_json(&owner, "index", &docs)?;
        self.inner.lock().unwrap().docs = docs;
        Ok(doc)
    }

    pub fn update_document(&self, mut updated: Document) -> VaultResult<Document> {
        let owner = self.current_owner()?;
        updated.modified_at = Some(now_iso());
        updated.tags = updated
            .tags
            .into_iter()
            .map(|t| t.trim().to_lowercase())
            .filter(|t| !t.is_empty())
            .collect();
        if !updated.renewal_required {
            updated.expiry = None;
        }
        if self.is_google_mode() {
            let rid = updated
                .remote_id
                .clone()
                .ok_or_else(|| VaultError::Message("Missing Drive file ID.".into()))?;
            let token = self.valid_access_token()?;
            let fname = format!("{}.{}", sanitize_filename(&updated.title), updated.kind.as_str());
            let res = self.drive.patch(
                &token,
                &rid,
                updated.version.as_deref(),
                &json!({
                    "name": fname,
                    "description": serde_json::to_string(&DriveClient::doc_to_description(&updated))?,
                }),
            )?;
            updated.version = res.get("version").and_then(|v| v.as_str()).map(ToString::to_string);
        }
        let mut docs = self.list_documents()?;
        if let Some(slot) = docs.iter_mut().find(|d| d.id == updated.id) {
            *slot = updated.clone();
        }
        self.store.put_json(&owner, "index", &docs)?;
        self.inner.lock().unwrap().docs = docs;
        Ok(updated)
    }

    pub fn set_trashed(&self, id: &str, trashed: bool) -> VaultResult<Document> {
        let docs = self.list_documents()?;
        let mut doc = docs
            .into_iter()
            .find(|d| d.id == id)
            .ok_or_else(|| VaultError::Message("Document not found.".into()))?;
        doc.deleted_at = if trashed { Some(now_iso()) } else { None };
        self.update_document(doc)
    }

    pub fn delete_permanently(&self, id: &str) -> VaultResult<()> {
        let owner = self.current_owner()?;
        let docs = self.list_documents()?;
        if let Some(doc) = docs.iter().find(|d| d.id == id) {
            if self.is_google_mode() {
                if let Some(rid) = doc.remote_id.as_deref() {
                    let token = self.valid_access_token()?;
                    self.drive.delete(&token, rid)?;
                }
            }
        }
        self.store.remove(&owner, &format!("file:{id}"));
        let next: Vec<Document> = docs.into_iter().filter(|d| d.id != id).collect();
        self.store.put_json(&owner, "index", &next)?;
        self.inner.lock().unwrap().docs = next;
        Ok(())
    }

    pub fn read_document_preview(&self, id: &str) -> VaultResult<DocumentPreview> {
        let owner = self.current_owner()?;
        let doc = self
            .list_documents()?
            .into_iter()
            .find(|d| d.id == id)
            .ok_or_else(|| VaultError::Message("Document not found.".into()))?;

        // Track browsed recents locally per account.
        let mut browsed: HashMap<String, String> =
            self.store.get_json(&owner, "browsed").unwrap_or_default();
        browsed.insert(doc.id.clone(), now_iso());
        let _ = self.store.put_json(&owner, "browsed", &browsed);

        let cache_key = format!("file:{}", doc.id);
        let (bytes, from_cache, offline) =
            if let Some(cached) = self.store.read_bytes(&owner, &cache_key) {
                (cached, true, self.inner.lock().unwrap().offline)
            } else if self.is_google_mode() {
                let rid = doc
                    .remote_id
                    .as_deref()
                    .ok_or_else(|| VaultError::Message("Document is not cached offline.".into()))?;
                let token = self.valid_access_token()?;
                let fetched = self.drive.download(&token, rid)?;
                let _ = self.store.write_bytes(&owner, &cache_key, &fetched);
                (fetched, false, false)
            } else {
                return Err(VaultError::Message("Encrypted local copy missing.".into()));
            };

        let safe_name = format!("{}.{}", sanitize_filename(&doc.title), doc.kind.as_str());
        let tmp_dir = std::env::temp_dir().join("vaulty-opened");
        let _ = fs::create_dir_all(&tmp_dir);
        let tmp_path = tmp_dir.join(format!("{}_{safe_name}", &doc.id[..8.min(doc.id.len())]));
        fs::write(&tmp_path, &bytes)?;

        let base64_data = if (bytes.len() as u64) <= PREVIEW_INLINE_BYTES
            && (doc.kind.is_image() || doc.kind == FileKind::Pdf)
        {
            Some(B64.encode(&bytes))
        } else {
            None
        };

        Ok(DocumentPreview {
            id: doc.id,
            name: safe_name,
            mime_type: doc.kind.mime_type().into(),
            size_bytes: bytes.len() as u64,
            from_cache,
            offline,
            base64_data,
            saved_temp_path: Some(tmp_path.to_string_lossy().into_owned()),
        })
    }

    pub fn export_document_to(&self, id: &str, dest_path: &str) -> VaultResult<()> {
        let preview = self.read_document_preview(id)?;
        let src = preview
            .saved_temp_path
            .ok_or_else(|| VaultError::Message("Could not prepare document bytes.".into()))?;
        fs::copy(src, dest_path)?;
        Ok(())
    }

    pub fn search(&self, query: &str, filter: &SearchFilter) -> VaultResult<Vec<Document>> {
        let q = query.trim().to_lowercase();
        let mut results: Vec<Document> = self
            .list_documents()?
            .into_iter()
            .filter(|d| d.deleted_at.is_none())
            .filter(|d| {
                q.is_empty()
                    || d.title.to_lowercase().contains(&q)
                    || d.belongs_to.to_lowercase().contains(&q)
                    || d.tags.iter().any(|t| t.to_lowercase().contains(&q))
            })
            .filter(|d| filter.kind.is_none() || filter.kind == Some(d.kind))
            .filter(|d| {
                filter
                    .owner
                    .as_deref()
                    .map(|o| o.trim().is_empty() || d.belongs_to.eq_ignore_ascii_case(o.trim()))
                    .unwrap_or(true)
            })
            .filter(|d| filter.renewal.is_none() || filter.renewal == Some(d.renewal_required))
            .filter(|d| filter.min.map(|m| d.size_bytes >= m).unwrap_or(true))
            .filter(|d| filter.max.map(|m| d.size_bytes <= m).unwrap_or(true))
            .filter(|d| {
                filter
                    .tags
                    .iter()
                    .all(|t| d.tags.iter().any(|dt| dt.eq_ignore_ascii_case(t)))
            })
            .collect();

        match filter.sort.as_str() {
            "title" => results.sort_by(|a, b| a.title.to_lowercase().cmp(&b.title.to_lowercase())),
            "expiry" => results.sort_by(|a, b| {
                let ea = a.expiry.as_deref().unwrap_or("9999-12-31");
                let eb = b.expiry.as_deref().unwrap_or("9999-12-31");
                ea.cmp(eb)
            }),
            "size" => results.sort_by(|a, b| b.size_bytes.cmp(&a.size_bytes)),
            _ => results.sort_by(|a, b| b.uploaded_at.cmp(&a.uploaded_at)),
        }
        Ok(results)
    }

    pub fn saved_searches(&self) -> VaultResult<Vec<SavedSearch>> {
        let owner = self.current_owner()?;
        Ok(self.store.get_json(&owner, "saved_searches").unwrap_or_default())
    }

    pub fn save_search(&self, search: SavedSearch) -> VaultResult<Vec<SavedSearch>> {
        let owner = self.current_owner()?;
        let mut list = self.saved_searches()?;
        list.retain(|s| !s.name.eq_ignore_ascii_case(&search.name));
        list.insert(0, search);
        list.truncate(20);
        self.store.put_json(&owner, "saved_searches", &list)?;
        Ok(list)
    }

    pub fn delete_saved_search(&self, name: &str) -> VaultResult<Vec<SavedSearch>> {
        let owner = self.current_owner()?;
        let mut list = self.saved_searches()?;
        list.retain(|s| !s.name.eq_ignore_ascii_case(name));
        self.store.put_json(&owner, "saved_searches", &list)?;
        Ok(list)
    }

    pub fn renewal_alerts(&self) -> VaultResult<Vec<RenewalAlert>> {
        let window = self.preferences().reminder_days as i64;
        let mut alerts = Vec::new();
        for d in self.list_documents()? {
            if d.deleted_at.is_some() || !d.renewal_required {
                continue;
            }
            let Some(days) = d.days_until_expiry() else {
                continue;
            };
            if days <= window {
                alerts.push(RenewalAlert {
                    document_id: d.id,
                    title: d.title,
                    belongs_to: d.belongs_to,
                    expiry: d.expiry.unwrap_or_default(),
                    days_remaining: days,
                    status: if days < 0 { "overdue".into() } else { "due_soon".into() },
                });
            }
        }
        alerts.sort_by_key(|a| a.days_remaining);
        Ok(alerts)
    }

    pub fn storage_info(&self) -> VaultResult<StorageInfo> {
        let owner = self.current_owner()?;
        let vault_bytes: u64 = self.list_documents()?.iter().map(|d| d.size_bytes).sum();
        if self.is_google_mode() {
            match self.valid_access_token().and_then(|tok| self.drive.storage_quota(&tok)) {
                Ok(q) => {
                    let _ = self.store.put_json(&owner, "quota", &q);
                    return Ok(q);
                }
                Err(_) => {
                    if let Some(mut cached) = self.store.get_json::<StorageInfo>(&owner, "quota") {
                        cached.offline = true;
                        return Ok(cached);
                    }
                }
            }
        }
        let cap = 15u64 * 1024 * 1024 * 1024;
        Ok(StorageInfo {
            total_bytes: Some(cap),
            used_bytes: vault_bytes,
            vault_bytes,
            other_bytes: 0,
            cached_at: Some(now_iso()),
            offline: true,
        })
    }

    pub fn cache_bytes(&self) -> u64 {
        self.current_owner()
            .map(|o| self.store.owner_cache_bytes(&o))
            .unwrap_or(0)
    }

    pub fn clear_file_cache(&self) -> VaultResult<()> {
        let owner = self.current_owner()?;
        for d in self.list_documents()? {
            if self.is_google_mode() {
                self.store.remove(&owner, &format!("file:{}", d.id));
            }
        }
        let _ = self.refresh_documents();
        Ok(())
    }

    pub fn export_backup_zip(&self, dest_path: &str) -> VaultResult<u64> {
        let owner = self.current_owner()?;
        let docs = self.list_documents()?;
        let file = fs::File::create(dest_path)?;
        let mut zip = zip::ZipWriter::new(file);
        let opts = zip::write::SimpleFileOptions::default()
            .compression_method(zip::CompressionMethod::Deflated);
        zip.start_file("metadata.json", opts)
            .map_err(|e| VaultError::Message(e.to_string()))?;
        zip.write_all(serde_json::to_string_pretty(&docs)?.as_bytes())?;
        for d in &docs {
            if let Some(bytes) = self.store.read_bytes(&owner, &format!("file:{}", d.id)) {
                let entry_name = format!(
                    "files/{}_{}.{}",
                    &d.id[..8.min(d.id.len())],
                    sanitize_filename(&d.title),
                    d.kind.as_str()
                );
                zip.start_file(entry_name, opts)
                    .map_err(|e| VaultError::Message(e.to_string()))?;
                zip.write_all(&bytes)?;
            }
        }
        zip.finish().map_err(|e| VaultError::Message(e.to_string()))?;
        Ok(fs::metadata(dest_path)?.len())
    }

    pub fn history(&self) -> Vec<TransferHistoryEntry> {
        self.store
            .get_json(GLOBAL_OWNER, "transfer_history")
            .unwrap_or_default()
    }

    pub fn record_history(&self, entry: TransferHistoryEntry) {
        let mut list = self.history();
        list.insert(0, entry);
        list.truncate(40);
        let _ = self.store.put_json(GLOBAL_OWNER, "transfer_history", &list);
    }

    pub fn clear_history(&self) {
        self.store.remove(GLOBAL_OWNER, "transfer_history");
    }
}

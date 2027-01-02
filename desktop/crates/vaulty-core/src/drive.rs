use crate::models::{Document, StorageInfo, VaultError, VaultResult};
use reqwest::blocking::{Client, Response};
use serde_json::{json, Value};
use std::time::Duration;

pub const NAMESPACE: &str = "vaulty-v1";
const FILE_FIELDS: &str = "id,name,mimeType,size,description,appProperties,version,modifiedTime";

pub struct DriveClient {
    http: Client,
    http_media: Client,
}

impl Default for DriveClient {
    fn default() -> Self {
        Self::new()
    }
}

impl DriveClient {
    pub fn new() -> Self {
        Self {
            http: Client::builder()
                .timeout(Duration::from_secs(6))
                .build()
                .unwrap_or_else(|_| Client::new()),
            http_media: Client::builder()
                .timeout(Duration::from_secs(120))
                .build()
                .unwrap_or_else(|_| Client::new()),
        }
    }

    fn map_status(resp: Response) -> VaultResult<Response> {
        let status = resp.status();
        if status.is_success() {
            return Ok(resp);
        }
        let code = status.as_u16();
        let body = resp.text().unwrap_or_default();
        let low = body.to_lowercase();
        match code {
            401 => Err(VaultError::Auth(
                "Google authorization expired. Reconnect Drive.".into(),
            )),
            403 if low.contains("storagequota") => Err(VaultError::Message(
                "Your Google storage is full. Free some space before uploading.".into(),
            )),
            403 if low.contains("accessnotconfigured") || low.contains("service_disabled") => {
                Err(VaultError::Message(
                    "Enable Google Drive API in your Google Cloud project.".into(),
                ))
            }
            404 => Err(VaultError::Message(
                "This file no longer exists in your vault. Refresh.".into(),
            )),
            412 => Err(VaultError::Message(
                "This file changed on another device. Refresh before editing.".into(),
            )),
            429 | 500..=599 => Err(VaultError::Message(
                "Google Drive is busy. Please retry in a moment.".into(),
            )),
            _ => Err(VaultError::Message(format!(
                "Drive returned HTTP {code}: {}",
                body.chars().take(180).collect::<String>()
            ))),
        }
    }

    pub fn list(&self, token: &str, kind: Option<&str>) -> VaultResult<Vec<Value>> {
        let mut out = Vec::new();
        let mut page_token: Option<String> = None;
        let q = match kind {
            Some(k) => format!(
                "appProperties has {{ key='vaultyApp' and value='{NAMESPACE}' }} and appProperties has {{ key='kind' and value='{k}' }}"
            ),
            None => format!("appProperties has {{ key='vaultyApp' and value='{NAMESPACE}' }}"),
        };
        loop {
            let mut req = self
                .http
                .get("https://www.googleapis.com/drive/v3/files")
                .bearer_auth(token)
                .query(&[
                    ("spaces", "appDataFolder"),
                    ("pageSize", "1000"),
                    ("q", q.as_str()),
                    ("fields", &format!("nextPageToken,files({FILE_FIELDS})")),
                ]);
            if let Some(pt) = page_token.as_deref() {
                req = req.query(&[("pageToken", pt)]);
            }
            let resp = req.send().map_err(|_| VaultError::Offline)?;
            let resp = Self::map_status(resp)?;
            let data: Value = resp.json().map_err(|_| VaultError::Offline)?;
            if let Some(files) = data.get("files").and_then(|v| v.as_array()) {
                out.extend(files.iter().cloned());
            }
            page_token = data
                .get("nextPageToken")
                .and_then(|v| v.as_str())
                .map(ToString::to_string);
            if page_token.is_none() {
                break;
            }
        }
        Ok(out)
    }

    pub fn download(&self, token: &str, file_id: &str) -> VaultResult<Vec<u8>> {
        let resp = self
            .http_media
            .get(format!("https://www.googleapis.com/drive/v3/files/{file_id}"))
            .bearer_auth(token)
            .query(&[("alt", "media")])
            .send()
            .map_err(|_| VaultError::Offline)?;
        let resp = Self::map_status(resp)?;
        Ok(resp.bytes().map_err(|_| VaultError::Offline)?.to_vec())
    }

    pub fn delete(&self, token: &str, file_id: &str) -> VaultResult<()> {
        let resp = self
            .http
            .delete(format!("https://www.googleapis.com/drive/v3/files/{file_id}"))
            .bearer_auth(token)
            .send()
            .map_err(|_| VaultError::Offline)?;
        if resp.status().as_u16() == 404 {
            return Ok(());
        }
        Self::map_status(resp)?;
        Ok(())
    }

    pub fn create_json(
        &self,
        token: &str,
        name: &str,
        kind: &str,
        data: &Value,
    ) -> VaultResult<Value> {
        let body = json!({
            "name": name,
            "mimeType": "application/json",
            "parents": ["appDataFolder"],
            "description": serde_json::to_string(data)?,
            "appProperties": { "vaultyApp": NAMESPACE, "kind": kind },
        });
        let resp = self
            .http
            .post("https://www.googleapis.com/drive/v3/files")
            .bearer_auth(token)
            .query(&[("fields", FILE_FIELDS)])
            .json(&body)
            .send()
            .map_err(|_| VaultError::Offline)?;
        Ok(Self::map_status(resp)?.json()?)
    }

    pub fn patch(
        &self,
        token: &str,
        file_id: &str,
        known_version: Option<&str>,
        update: &Value,
    ) -> VaultResult<Value> {
        let meta_resp = self
            .http
            .get(format!("https://www.googleapis.com/drive/v3/files/{file_id}"))
            .bearer_auth(token)
            .query(&[("fields", FILE_FIELDS)])
            .send()
            .map_err(|_| VaultError::Offline)?;
        let meta_resp = Self::map_status(meta_resp)?;
        let etag = meta_resp
            .headers()
            .get("etag")
            .and_then(|v| v.to_str().ok())
            .map(ToString::to_string);
        let latest: Value = meta_resp.json()?;
        if let (Some(known), Some(actual)) =
            (known_version, latest.get("version").and_then(|v| v.as_str()))
        {
            if known != actual {
                return Err(VaultError::Message(
                    "This item changed on another device. Refresh and try again.".into(),
                ));
            }
        }
        let mut req = self
            .http
            .patch(format!("https://www.googleapis.com/drive/v3/files/{file_id}"))
            .bearer_auth(token)
            .query(&[("fields", FILE_FIELDS)])
            .json(update);
        if let Some(tag) = etag {
            req = req.header("If-Match", tag);
        }
        let resp = req.send().map_err(|_| VaultError::Offline)?;
        Ok(Self::map_status(resp)?.json()?)
    }

    pub fn upload_resumable(
        &self,
        token: &str,
        metadata: &Value,
        bytes: &[u8],
        mime_type: &str,
    ) -> VaultResult<Value> {
        let begin = self
            .http_media
            .post("https://www.googleapis.com/upload/drive/v3/files")
            .bearer_auth(token)
            .query(&[("uploadType", "resumable"), ("fields", FILE_FIELDS)])
            .header("X-Upload-Content-Type", mime_type)
            .header("X-Upload-Content-Length", bytes.len().to_string())
            .json(metadata)
            .send()
            .map_err(|_| VaultError::Offline)?;
        let begin = Self::map_status(begin)?;
        let location = begin
            .headers()
            .get("location")
            .and_then(|v| v.to_str().ok())
            .ok_or_else(|| VaultError::Message("Drive did not return upload session URL.".into()))?
            .to_string();
        let resp = self
            .http_media
            .put(&location)
            .bearer_auth(token)
            .header("Content-Type", mime_type)
            .header("Content-Range", format!("bytes 0-{}/{}", bytes.len().saturating_sub(1), bytes.len()))
            .body(bytes.to_vec())
            .send()
            .map_err(|_| VaultError::Offline)?;
        Ok(Self::map_status(resp)?.json()?)
    }

    pub fn storage_quota(&self, token: &str) -> VaultResult<StorageInfo> {
        let resp = self
            .http
            .get("https://www.googleapis.com/drive/v3/about")
            .bearer_auth(token)
            .query(&[("fields", "storageQuota")])
            .send()
            .map_err(|_| VaultError::Offline)?;
        let about: Value = Self::map_status(resp)?.json()?;
        let q = about.get("storageQuota").cloned().unwrap_or(json!({}));
        let limit = q.get("limit").and_then(|v| v.as_str()).and_then(|s| s.parse::<u64>().ok());
        let used = q
            .get("usage")
            .and_then(|v| v.as_str())
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(0);
        let files = self.list(token, None)?;
        let vault: u64 = files
            .iter()
            .filter_map(|f| f.get("size").and_then(|v| v.as_str()).and_then(|s| s.parse::<u64>().ok()))
            .sum();
        Ok(StorageInfo {
            total_bytes: limit,
            used_bytes: used,
            vault_bytes: vault,
            other_bytes: used.saturating_sub(vault),
            cached_at: Some(chrono::Utc::now().to_rfc3339()),
            offline: false,
        })
    }

    pub fn doc_to_description(doc: &Document) -> Value {
        json!({
            "schema": 1,
            "id": doc.id,
            "title": doc.title,
            "belongsTo": doc.belongs_to,
            "kind": doc.kind.as_str(),
            "modifiedAt": doc.modified_at,
            "uploadedAt": doc.uploaded_at,
            "renewalRequired": doc.renewal_required,
            "expiry": doc.expiry.as_deref().map(|s| s.get(..10).unwrap_or(s)),
            "tags": doc.tags,
            "deletedAt": doc.deleted_at,
        })
    }

    pub fn doc_from_file(f: &Value) -> Option<Document> {
        let desc_str = f.get("description")?.as_str()?;
        let mut desc: Value = serde_json::from_str(desc_str).ok()?;
        let actual_bytes = f
            .get("size")
            .and_then(|v| v.as_str())
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(0);
        if let Some(obj) = desc.as_object_mut() {
            obj.insert("sizeBytes".into(), json!(actual_bytes));
            if let Some(rid) = f.get("id") {
                obj.insert("remoteId".into(), rid.clone());
            }
            if let Some(ver) = f.get("version") {
                obj.insert("version".into(), ver.clone());
            }
        }
        serde_json::from_value(desc).ok()
    }
}

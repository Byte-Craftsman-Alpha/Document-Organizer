use serde_json::Value;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use tauri::{AppHandle, Emitter, Manager, State, WebviewUrl, WebviewWindowBuilder};
use vaulty_core::hardware::detect_capabilities;
use vaulty_core::models::{
    AccountState, Document, DocumentPreview, HardwareCapabilities, OAuthStatus, PairingInfo,
    RenewalAlert, SavedSearch, SearchFilter, StorageInfo, TransferConfig, TransferHistoryEntry,
    TransferPeer, TransferSnapshot, VaultPreferences,
};
use vaulty_core::oauth::run_pkce_login;
use vaulty_core::transfer::{
    build_pairing_info, parse_pairing_uri, scan_lan_peers, TransferEvent, TransferManager,
    DEFAULT_TRANSFER_PORT,
};
use vaulty_core::vault_ops::VaultService;

struct AppState {
    vault: Arc<VaultService>,
    transfer: Arc<TransferManager>,
    oauth_cancel: Arc<AtomicBool>,
}

fn map_err<E: std::fmt::Display>(e: E) -> String {
    e.to_string()
}

fn emit_transfer_events(app: AppHandle, vault: Arc<VaultService>) -> Arc<dyn Fn(TransferEvent) + Send + Sync> {
    Arc::new(move |evt| match evt {
        TransferEvent::Snapshot(s) => {
            let _ = app.emit("transfer-snapshot", &s);
        }
        TransferEvent::IncomingApproval(req) => {
            let _ = app.emit("transfer-incoming", &req);
        }
        TransferEvent::History(entry) => {
            vault.record_history(entry);
            let _ = app.emit("transfer-history-updated", vault.history());
        }
    })
}

#[tauri::command]
fn get_account_state(state: State<'_, AppState>) -> AccountState {
    state.vault.account_state()
}

#[tauri::command]
fn open_local_vault(state: State<'_, AppState>) -> Result<AccountState, String> {
    state.vault.open_local_vault().map_err(map_err)
}

#[tauri::command]
fn sign_out(state: State<'_, AppState>, clear_local: bool) -> Result<AccountState, String> {
    state.vault.sign_out(clear_local).map_err(map_err)
}

#[tauri::command]
fn set_app_lock(state: State<'_, AppState>, pin: Option<String>) -> Result<AccountState, String> {
    state.vault.set_app_lock(pin).map_err(map_err)
}

#[tauri::command]
fn unlock_vault(state: State<'_, AppState>, pin: String) -> Result<bool, String> {
    state.vault.unlock(&pin).map_err(map_err)
}

#[tauri::command]
fn get_preferences(state: State<'_, AppState>) -> VaultPreferences {
    state.vault.preferences()
}

#[tauri::command]
fn save_preferences(
    state: State<'_, AppState>,
    prefs: VaultPreferences,
) -> Result<VaultPreferences, String> {
    state.vault.save_preferences(prefs).map_err(map_err)
}

/// Opens Vaulty's own branded, customized Google OAuth login window.
#[tauri::command]
fn open_oauth_window(app: AppHandle) -> Result<(), String> {
    if let Some(win) = app.get_webview_window("oauth") {
        let _ = win.show();
        let _ = win.set_focus();
        return Ok(());
    }
    WebviewWindowBuilder::new(&app, "oauth", WebviewUrl::App("oauth.html".into()))
        .title("Sign in to Vaulty with Google")
        .inner_size(480.0, 650.0)
        .min_inner_size(420.0, 560.0)
        .resizable(true)
        .center()
        .build()
        .map_err(map_err)?;
    Ok(())
}

#[tauri::command]
fn cancel_google_oauth(state: State<'_, AppState>) {
    state.oauth_cancel.store(true, Ordering::Release);
}

#[tauri::command]
async fn start_google_oauth(
    app: AppHandle,
    state: State<'_, AppState>,
    client_id: String,
    client_secret: String,
) -> Result<AccountState, String> {
    state.oauth_cancel.store(false, Ordering::Release);
    let cancel_flag = Arc::clone(&state.oauth_cancel);
    let vault = Arc::clone(&state.vault);
    let app_c = app.clone();

    // Persist client config immediately for future sessions.
    let mut prefs = vault.preferences();
    prefs.google_client_id = client_id.trim().to_string();
    prefs.google_client_secret = client_secret.trim().to_string();
    let _ = vault.save_preferences(prefs);

    let tokens = tokio::task::spawn_blocking(move || {
        run_pkce_login(
            client_id,
            client_secret,
            |status: OAuthStatus| {
                let _ = app_c.emit("oauth-status", &status);
            },
            || cancel_flag.load(Ordering::Acquire),
        )
    })
    .await
    .map_err(map_err)?
    .map_err(|e| {
        let _ = app.emit(
            "oauth-status",
            &OAuthStatus {
                stage: "error".into(),
                message: e.to_string(),
                auth_url: None,
                email: None,
            },
        );
        e.to_string()
    })?;

    let acc = vault.complete_google_login(tokens).map_err(map_err)?;
    let _ = app.emit("account-updated", &acc);
    if let Some(win) = app.get_webview_window("oauth") {
        let _ = win.close();
    }
    Ok(acc)
}

#[tauri::command]
async fn list_documents(
    state: State<'_, AppState>,
    refresh: bool,
) -> Result<Vec<Document>, String> {
    let vault = Arc::clone(&state.vault);
    tokio::task::spawn_blocking(move || {
        if refresh {
            vault.refresh_documents()
        } else {
            vault.list_documents()
        }
    })
    .await
    .map_err(map_err)?
    .map_err(map_err)
}

#[tauri::command]
async fn upload_document(
    state: State<'_, AppState>,
    path: String,
    title: Option<String>,
    belongs_to: String,
    tags: Vec<String>,
    renewal_required: bool,
    expiry: Option<String>,
) -> Result<Document, String> {
    let vault = Arc::clone(&state.vault);
    tokio::task::spawn_blocking(move || {
        vault.upload_file(&path, title, belongs_to, tags, renewal_required, expiry)
    })
    .await
    .map_err(map_err)?
    .map_err(map_err)
}

#[tauri::command]
async fn update_document(
    state: State<'_, AppState>,
    doc: Document,
) -> Result<Document, String> {
    let vault = Arc::clone(&state.vault);
    tokio::task::spawn_blocking(move || vault.update_document(doc))
        .await
        .map_err(map_err)?
        .map_err(map_err)
}

#[tauri::command]
async fn set_trashed(
    state: State<'_, AppState>,
    id: String,
    trashed: bool,
) -> Result<Document, String> {
    let vault = Arc::clone(&state.vault);
    tokio::task::spawn_blocking(move || vault.set_trashed(&id, trashed))
        .await
        .map_err(map_err)?
        .map_err(map_err)
}

#[tauri::command]
async fn delete_permanently(state: State<'_, AppState>, id: String) -> Result<(), String> {
    let vault = Arc::clone(&state.vault);
    tokio::task::spawn_blocking(move || vault.delete_permanently(&id))
        .await
        .map_err(map_err)?
        .map_err(map_err)
}

#[tauri::command]
async fn read_document_preview(
    state: State<'_, AppState>,
    id: String,
) -> Result<DocumentPreview, String> {
    let vault = Arc::clone(&state.vault);
    tokio::task::spawn_blocking(move || vault.read_document_preview(&id))
        .await
        .map_err(map_err)?
        .map_err(map_err)
}

#[tauri::command]
fn open_path_external(path: String) -> Result<(), String> {
    open::that(&path).map_err(map_err)
}

#[tauri::command]
async fn export_document(
    state: State<'_, AppState>,
    id: String,
    dest_path: String,
) -> Result<(), String> {
    let vault = Arc::clone(&state.vault);
    tokio::task::spawn_blocking(move || vault.export_document_to(&id, &dest_path))
        .await
        .map_err(map_err)?
        .map_err(map_err)
}

#[tauri::command]
fn search_documents(
    state: State<'_, AppState>,
    query: String,
    filter: SearchFilter,
) -> Result<Vec<Document>, String> {
    state.vault.search(&query, &filter).map_err(map_err)
}

#[tauri::command]
fn get_saved_searches(state: State<'_, AppState>) -> Result<Vec<SavedSearch>, String> {
    state.vault.saved_searches().map_err(map_err)
}

#[tauri::command]
fn save_search(
    state: State<'_, AppState>,
    search: SavedSearch,
) -> Result<Vec<SavedSearch>, String> {
    state.vault.save_search(search).map_err(map_err)
}

#[tauri::command]
fn delete_saved_search(
    state: State<'_, AppState>,
    name: String,
) -> Result<Vec<SavedSearch>, String> {
    state.vault.delete_saved_search(&name).map_err(map_err)
}

#[tauri::command]
fn get_renewal_alerts(state: State<'_, AppState>) -> Result<Vec<RenewalAlert>, String> {
    state.vault.renewal_alerts().map_err(map_err)
}

#[tauri::command]
async fn get_storage_info(state: State<'_, AppState>) -> Result<StorageInfo, String> {
    let vault = Arc::clone(&state.vault);
    tokio::task::spawn_blocking(move || vault.storage_info())
        .await
        .map_err(map_err)?
        .map_err(map_err)
}

#[tauri::command]
fn get_cache_bytes(state: State<'_, AppState>) -> u64 {
    state.vault.cache_bytes()
}

#[tauri::command]
async fn clear_file_cache(state: State<'_, AppState>) -> Result<(), String> {
    let vault = Arc::clone(&state.vault);
    tokio::task::spawn_blocking(move || vault.clear_file_cache())
        .await
        .map_err(map_err)?
        .map_err(map_err)
}

#[tauri::command]
async fn export_backup_zip(
    state: State<'_, AppState>,
    dest_path: String,
) -> Result<u64, String> {
    let vault = Arc::clone(&state.vault);
    tokio::task::spawn_blocking(move || vault.export_backup_zip(&dest_path))
        .await
        .map_err(map_err)?
        .map_err(map_err)
}

// ── Direct Share USB + LAN (Rust Data Plane v3.1) ───────────────────────────

#[tauri::command]
async fn get_hardware_caps() -> Result<HardwareCapabilities, String> {
    tokio::task::spawn_blocking(detect_capabilities)
        .await
        .map_err(map_err)
}

#[tauri::command]
async fn scan_peers(
    state: State<'_, AppState>,
    duration_ms: Option<u64>,
) -> Result<Vec<TransferPeer>, String> {
    let local_id = state.transfer.local_id.clone();
    let local_name = state.vault.preferences().device_name;
    let dur = duration_ms.unwrap_or(3500);
    tokio::task::spawn_blocking(move || {
        scan_lan_peers(&local_id, &local_name, DEFAULT_TRANSFER_PORT, dur)
    })
    .await
    .map_err(map_err)
}

#[tauri::command]
async fn start_receiving(
    app: AppHandle,
    state: State<'_, AppState>,
    output_dir: Option<String>,
) -> Result<PairingInfo, String> {
    let name = state.vault.preferences().device_name;
    let cb = emit_transfer_events(app, Arc::clone(&state.vault));
    state
        .transfer
        .start_receiving(name, DEFAULT_TRANSFER_PORT, output_dir.map(PathBuf::from), cb)
        .await
        .map_err(map_err)
}

#[tauri::command]
fn stop_receiving(state: State<'_, AppState>) {
    state.transfer.stop_receiving();
}

#[tauri::command]
fn refresh_pairing_qr(state: State<'_, AppState>, custom_host: Option<String>) -> PairingInfo {
    let name = state.vault.preferences().device_name;
    build_pairing_info(&name, DEFAULT_TRANSFER_PORT, custom_host.as_deref())
}

#[tauri::command]
fn parse_qr_payload(raw: String) -> Result<Value, String> {
    let (ip, port, name) = parse_pairing_uri(&raw).map_err(map_err)?;
    Ok(serde_json::json!({ "host": ip, "port": port, "name": name }))
}

#[tauri::command]
fn respond_approval(state: State<'_, AppState>, transfer_id: String, accept: bool) {
    state.transfer.respond_approval(&transfer_id, accept);
}

#[tauri::command]
async fn send_direct_file(
    app: AppHandle,
    state: State<'_, AppState>,
    file_path: String,
    host: String,
    port: u16,
    config: TransferConfig,
) -> Result<TransferSnapshot, String> {
    if port == 0 {
        return Err("Enter a valid port between 1 and 65535.".into());
    }
    let name = state.vault.preferences().device_name;
    let cb = emit_transfer_events(app, Arc::clone(&state.vault));
    state
        .transfer
        .send_file(file_path, host.trim().to_string(), port, name, config, cb)
        .await
        .map_err(map_err)
}

#[tauri::command]
fn cancel_transfer(state: State<'_, AppState>) {
    state.transfer.cancel_active();
}

#[tauri::command]
fn pause_transfer(state: State<'_, AppState>, paused: bool) {
    state.transfer.pause_active(paused);
}

#[tauri::command]
fn get_transfer_snapshot(state: State<'_, AppState>) -> TransferSnapshot {
    state.transfer.last_snapshot()
}

#[tauri::command]
fn reset_transfer_snapshot(state: State<'_, AppState>) {
    state.transfer.reset_idle();
}

#[tauri::command]
fn get_transfer_history(state: State<'_, AppState>) -> Vec<TransferHistoryEntry> {
    state.vault.history()
}

#[tauri::command]
fn clear_transfer_history(state: State<'_, AppState>) {
    state.vault.clear_history();
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_notification::init())
        .setup(|app| {
            let data_dir = app
                .path()
                .app_data_dir()
                .unwrap_or_else(|_| std::env::temp_dir().join("vaulty-desktop"))
                .join("vault-encrypted");
            let vault = Arc::new(VaultService::open(data_dir).expect("init encrypted vault store"));
            let transfer = Arc::new(TransferManager::new());
            app.manage(AppState {
                vault,
                transfer,
                oauth_cancel: Arc::new(AtomicBool::new(false)),
            });
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            get_account_state,
            open_local_vault,
            sign_out,
            set_app_lock,
            unlock_vault,
            get_preferences,
            save_preferences,
            open_oauth_window,
            cancel_google_oauth,
            start_google_oauth,
            list_documents,
            upload_document,
            update_document,
            set_trashed,
            delete_permanently,
            read_document_preview,
            open_path_external,
            export_document,
            search_documents,
            get_saved_searches,
            save_search,
            delete_saved_search,
            get_renewal_alerts,
            get_storage_info,
            get_cache_bytes,
            clear_file_cache,
            export_backup_zip,
            get_hardware_caps,
            scan_peers,
            start_receiving,
            stop_receiving,
            refresh_pairing_qr,
            parse_qr_payload,
            respond_approval,
            send_direct_file,
            cancel_transfer,
            pause_transfer,
            get_transfer_snapshot,
            reset_transfer_snapshot,
            get_transfer_history,
            clear_transfer_history,
        ])
        .run(tauri::generate_context!())
        .expect("error while running Vaulty Desktop");
}

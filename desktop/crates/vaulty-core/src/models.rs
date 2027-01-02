use chrono::{DateTime, NaiveDate, Utc};
use serde::{Deserialize, Serialize};
use thiserror::Error;

#[derive(Error, Debug)]
pub enum VaultError {
    #[error("{0}")]
    Message(String),
    #[error("Offline: showing encrypted local cache. Reconnect to sync.")]
    Offline,
    #[error("Authentication required: {0}")]
    Auth(String),
    #[error("IO error: {0}")]
    Io(#[from] std::io::Error),
    #[error("JSON error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("HTTP error: {0}")]
    Http(#[from] reqwest::Error),
}

pub type VaultResult<T> = Result<T, VaultError>;

/// Matches Android `FileKind` enum names verbatim for Drive JSON parity.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum FileKind {
    Pdf,
    Jpg,
    Docx,
    Png,
    Webp,
    Gif,
    Heic,
}

impl FileKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            FileKind::Pdf => "pdf",
            FileKind::Jpg => "jpg",
            FileKind::Docx => "docx",
            FileKind::Png => "png",
            FileKind::Webp => "webp",
            FileKind::Gif => "gif",
            FileKind::Heic => "heic",
        }
    }

    pub fn mime_type(&self) -> &'static str {
        match self {
            FileKind::Pdf => "application/pdf",
            FileKind::Jpg => "image/jpeg",
            FileKind::Docx => {
                "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
            }
            FileKind::Png => "image/png",
            FileKind::Webp => "image/webp",
            FileKind::Gif => "image/gif",
            FileKind::Heic => "image/heic",
        }
    }

    pub fn is_image(&self) -> bool {
        matches!(
            self,
            FileKind::Jpg | FileKind::Png | FileKind::Webp | FileKind::Gif | FileKind::Heic
        )
    }

    /// Sniffs actual file content magic bytes (rejecting renamed ZIPs/executables).
    pub fn detect(bytes: &[u8]) -> VaultResult<Self> {
        if bytes.is_empty() {
            return Err(VaultError::Message("File is empty.".into()));
        }
        if bytes.len() >= 4 && &bytes[..4] == b"%PDF" {
            return Ok(FileKind::Pdf);
        }
        if bytes.len() >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return Ok(FileKind::Jpg);
        }
        if bytes.len() >= 8 && bytes[..8] == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
            return Ok(FileKind::Png);
        }
        if bytes.len() >= 6 && (&bytes[..6] == b"GIF87a" || &bytes[..6] == b"GIF89a") {
            return Ok(FileKind::Gif);
        }
        if bytes.len() >= 12 && &bytes[..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
            return Ok(FileKind::Webp);
        }
        if bytes.len() >= 12
            && &bytes[4..8] == b"ftyp"
            && matches!(
                &bytes[8..12],
                b"heic" | b"heix" | b"hevc" | b"hevx" | b"mif1" | b"msf1"
            )
        {
            return Ok(FileKind::Heic);
        }
        if bytes.len() >= 4 && &bytes[..4] == b"PK\x03\x04" {
            let cursor = std::io::Cursor::new(bytes);
            if let Ok(mut archive) = zip::ZipArchive::new(cursor) {
                let mut has_ct = false;
                let mut has_doc = false;
                for i in 0..archive.len() {
                    if let Ok(entry) = archive.by_index(i) {
                        let name = entry.name();
                        if name == "[Content_Types].xml" {
                            has_ct = true;
                        }
                        if name == "word/document.xml" {
                            has_doc = true;
                        }
                    }
                }
                if has_ct && has_doc {
                    return Ok(FileKind::Docx);
                }
            }
            return Err(VaultError::Message(
                "Unsupported ZIP archive. Only PDF, JPG, PNG, WEBP, GIF, HEIC, and DOCX files are allowed.".into(),
            ));
        }
        Err(VaultError::Message(
            "Unsupported file type. Upload PDF, JPG, PNG, WEBP, GIF, HEIC, or DOCX.".into(),
        ))
    }
}

/// Exact `DriveCodec.document` JSON schema (`schema: 1`).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Document {
    #[serde(default = "default_schema")]
    pub schema: u32,
    pub id: String,
    pub title: String,
    pub belongs_to: String,
    pub kind: FileKind,
    #[serde(default)]
    pub size_bytes: u64,
    pub uploaded_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modified_at: Option<String>,
    #[serde(default)]
    pub renewal_required: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expiry: Option<String>, // YYYY-MM-DD
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub deleted_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default)]
    pub cached_locally: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_browsed_at: Option<String>,
}

fn default_schema() -> u32 {
    1
}

impl Document {
    pub fn days_until_expiry(&self) -> Option<i64> {
        let s = self.expiry.as_deref()?;
        let date = NaiveDate::parse_from_str(s.get(..10)?, "%Y-%m-%d").ok()?;
        let today = Utc::now().date_naive();
        Some((date - today).num_days())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VaultPreferences {
    #[serde(default = "default_theme")]
    pub theme: String, // "system" | "light" | "dark"
    #[serde(default)]
    pub language: String, // "en" | "hi"
    #[serde(default)]
    pub biometric: bool, // App Lock enabled
    #[serde(default = "default_reminder_days")]
    pub reminder_days: u32, // 7 | 14 | 30
    #[serde(default)]
    pub notice_seen: bool,
    #[serde(default)]
    pub reminders_enabled: bool,
    #[serde(default = "default_cache_mb")]
    pub cache_limit_mb: u32,
    #[serde(default)]
    pub device_name: String,
    #[serde(default)]
    pub google_client_id: String,
    #[serde(default)]
    pub google_client_secret: String,
}

fn default_theme() -> String {
    "system".into()
}
fn default_reminder_days() -> u32 {
    30
}
fn default_cache_mb() -> u32 {
    256
}

impl Default for VaultPreferences {
    fn default() -> Self {
        Self {
            theme: "system".into(),
            language: "en".into(),
            biometric: false,
            reminder_days: 30,
            notice_seen: false,
            reminders_enabled: true,
            cache_limit_mb: 256,
            device_name: hostname_fallback(),
            google_client_id: "975496398940-67nf7ttnueibmng11hitb4qf9k2lvmaq.apps.googleusercontent.com".into(),
            google_client_secret: String::new(),
        }
    }
}

pub fn hostname_fallback() -> String {
    std::env::var("HOSTNAME")
        .or_else(|_| std::env::var("COMPUTERNAME"))
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| {
            if cfg!(target_os = "windows") {
                "Vaulty Windows".into()
            } else {
                "Vaulty Linux".into()
            }
        })
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct SearchFilter {
    #[serde(default)]
    pub kind: Option<FileKind>,
    #[serde(default)]
    pub owner: Option<String>,
    #[serde(default)]
    pub renewal: Option<bool>,
    #[serde(default)]
    pub upload_from: Option<String>,
    #[serde(default)]
    pub upload_to: Option<String>,
    #[serde(default)]
    pub expiry_from: Option<String>,
    #[serde(default)]
    pub expiry_to: Option<String>,
    #[serde(default)]
    pub min: Option<u64>,
    #[serde(default)]
    pub max: Option<u64>,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default = "default_sort")]
    pub sort: String, // "newest" | "title" | "expiry" | "size"
}

fn default_sort() -> String {
    "newest".into()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedSearch {
    pub name: String,
    pub query: String,
    pub filter: SearchFilter,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StorageInfo {
    pub total_bytes: Option<u64>,
    pub used_bytes: u64,
    pub vault_bytes: u64,
    pub other_bytes: u64,
    pub cached_at: Option<String>,
    pub offline: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountState {
    pub mode: String, // "signed_out" | "google" | "local"
    pub id: Option<String>,
    pub name: Option<String>,
    pub email: Option<String>,
    pub picture: Option<String>,
    pub drive_ready: bool,
    pub offline: bool,
    pub lock_enabled: bool,
    pub locked: bool,
    pub error: Option<String>,
}

impl Default for AccountState {
    fn default() -> Self {
        Self {
            mode: "signed_out".into(),
            id: None,
            name: None,
            email: None,
            picture: None,
            drive_ready: false,
            offline: false,
            lock_enabled: false,
            locked: false,
            error: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OAuthStatus {
    pub stage: String, // "idle" | "listening" | "waiting_browser" | "exchanging" | "verifying" | "done" | "error"
    pub message: String,
    pub auth_url: Option<String>,
    pub email: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DocumentPreview {
    pub id: String,
    pub name: String,
    pub mime_type: String,
    pub size_bytes: u64,
    pub from_cache: bool,
    pub offline: bool,
    /// Base64 data for images/PDFs up to 16 MB; larger files save to temp and open externally.
    pub base64_data: Option<String>,
    pub saved_temp_path: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RenewalAlert {
    pub document_id: String,
    pub title: String,
    pub belongs_to: String,
    pub expiry: String,
    pub days_remaining: i64,
    pub status: String, // "overdue" | "due_soon"
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HardwareCapabilities {
    pub os_name: String,
    pub arch: String,
    pub cpu_brand: String,
    pub cpu_cores: usize,
    pub total_ram_mb: u64,
    pub avail_ram_mb: u64,
    pub has_aes_hw: bool,
    pub has_avx2: bool,
    pub has_sha_hw: bool,
    pub crypto_accel_label: String,
    pub gpu_name: String,
    pub gpu_compositing_enabled: bool,
    pub wifi_standard: String,
    pub wifi_freq_mhz: u32,
    pub wifi_link_mbps: u32,
    pub ethernet_active: bool,
    pub usb_version: String,
    pub has_usb3: bool,
    pub adb_connected: bool,
    pub adb_device_serial: Option<String>,
    pub lan_addresses: Vec<String>,
    pub usb_addresses: Vec<String>,
    pub estimated_max_mbps: f64,
    pub recommended_streams: u32,
    pub recommended_chunk_bytes: usize,
    pub recommended_inflight_mb: u32,
    pub recommended_socket_buf_mb: u32,
    pub recommended_method: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TransferPeer {
    pub id: String,
    pub name: String,
    pub host: String,
    pub port: u16,
    pub mediums: Vec<String>,
    pub is_receiving: bool,
    pub max_estimated_mbps: Option<f64>,
    pub has_usb3: bool,
    pub cpu_cores: Option<u32>,
    pub last_seen_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TransferConfig {
    #[serde(default = "yes")]
    pub wifi_enabled: bool,
    #[serde(default = "yes")]
    pub usb_enabled: bool,
    #[serde(default)]
    pub turbo_wire_speed: bool,
    #[serde(default = "yes")]
    pub auto_compress: bool,
    #[serde(default = "default_streams")]
    pub parallel_streams: u32,
    #[serde(default = "default_inflight")]
    pub max_inflight_mb: u32,
}

fn yes() -> bool {
    true
}
fn default_streams() -> u32 {
    4
}
fn default_inflight() -> u32 {
    16
}

impl Default for TransferConfig {
    fn default() -> Self {
        Self {
            wifi_enabled: true,
            usb_enabled: true,
            turbo_wire_speed: false,
            auto_compress: true,
            parallel_streams: 4,
            max_inflight_mb: 16,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TransferSnapshot {
    pub state: String, // idle|scanning|preparing|waitingApproval|transferring|reconstructing|paused|verifying|completed|declined|failed|cancelled
    pub file_name: Option<String>,
    pub total_bytes: u64,
    pub transferred_bytes: u64,
    pub completed_chunks: usize,
    pub total_chunks: usize,
    pub aggregate_speed_bps: f64,
    pub peak_speed_bps: f64,
    pub wire_bytes: u64,
    pub hedged_chunks: u64,
    pub retried_chunks: u64,
    pub pairing_pin: Option<String>,
    pub error: Option<String>,
    pub output_path: Option<String>,
    pub stage_index: u32,
    pub stage_title: Option<String>,
    pub stage_detail: Option<String>,
    pub cancelled_by: Option<String>,
    pub elapsed_ms: u64,
    pub mediums: Vec<String>,
    pub delta_reused_pct: Option<f64>,
    pub engine_mode: Option<String>,
}

impl Default for TransferSnapshot {
    fn default() -> Self {
        Self {
            state: "idle".into(),
            file_name: None,
            total_bytes: 0,
            transferred_bytes: 0,
            completed_chunks: 0,
            total_chunks: 0,
            aggregate_speed_bps: 0.0,
            peak_speed_bps: 0.0,
            wire_bytes: 0,
            hedged_chunks: 0,
            retried_chunks: 0,
            pairing_pin: None,
            error: None,
            output_path: None,
            stage_index: 0,
            stage_title: None,
            stage_detail: None,
            cancelled_by: None,
            elapsed_ms: 0,
            mediums: Vec::new(),
            delta_reused_pct: None,
            engine_mode: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IncomingApproval {
    pub transfer_id: String,
    pub sender_name: String,
    pub file_name: String,
    pub size_bytes: u64,
    pub mediums: Vec<String>,
    pub pairing_pin: String,
    pub estimated_secs: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TransferHistoryEntry {
    pub file_name: String,
    pub size_bytes: u64,
    pub direction: String, // "sent" | "received"
    pub status: String,
    pub duration_ms: u64,
    pub peak_bps: f64,
    pub mediums: Vec<String>,
    pub at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairingInfo {
    pub uri: String,
    pub qr_svg: String,
    pub host: String,
    pub port: u16,
    pub device_name: String,
    pub expires_at_ms: i64,
    pub lan_addresses: Vec<String>,
    pub usb_addresses: Vec<String>,
}

pub fn now_iso() -> String {
    Utc::now().to_rfc3339()
}

pub fn sanitize_filename(name: &str) -> String {
    let base = std::path::Path::new(name)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("document");
    let cleaned: String = base
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-' | ' ') {
                c
            } else {
                '_'
            }
        })
        .collect();
    let trimmed = cleaned.trim().trim_matches('.');
    if trimmed.is_empty() {
        "document".into()
    } else {
        trimmed.into()
    }
}

pub fn parse_rfc3339(s: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(s).ok().map(|d| d.with_timezone(&Utc))
}

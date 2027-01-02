use crate::hardware::{
    detect_capabilities, detect_local_ipv4s, ensure_adb_forward, ensure_adb_reverse,
    remove_adb_forward, remove_adb_reverse,
};
use crate::models::{
    now_iso, sanitize_filename, IncomingApproval, PairingInfo, TransferConfig,
    TransferHistoryEntry, TransferPeer, TransferSnapshot, VaultError, VaultResult,
};
use aes_gcm::aead::{AeadInPlace, KeyInit};
use aes_gcm::{Aes256Gcm, Nonce, Tag};
use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine;
use hkdf::Hkdf;
use qrcode::render::svg;
use qrcode::QrCode;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::ffi::CString;
use std::fs;
use std::net::{SocketAddr, UdpSocket};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, oneshot};
use uuid::Uuid;
use vaulty_rust_chunker::dataplane::{
    vaulty_dp_cancel, vaulty_dp_free, vaulty_dp_pause, vaulty_dp_recv_start, vaulty_dp_send_start,
    vaulty_dp_status, DpHandle, DpStats, STATE_CANCELLED, STATE_COMPLETED, STATE_FAILED,
    STATE_PAUSED,
};
use vaulty_rust_chunker::delta::{
    vaulty_blake3_file, vaulty_fastcdc_apply_delta, vaulty_fastcdc_plan_delta,
    vaulty_fastcdc_signature, DeltaStats,
};
use x25519_dalek::{EphemeralSecret, PublicKey};

pub const DISCOVERY_PORT: u16 = 45788;
pub const DEFAULT_TRANSFER_PORT: u16 = 45789;
const BEACON_MAGIC: &str = "vaulty-peer-v1";

// Exact binary VT frame envelope matching Android `TransferFrame`.
const MAGIC0: u8 = 0x56; // 'V'
const MAGIC1: u8 = 0x54; // 'T'
const VERSION: u8 = 0x01;
const HEADER_SIZE: usize = 20;
const MAX_PAYLOAD: usize = 16 * 1024 * 1024 + 128 * 1024;

pub const FT_HELLO: u8 = 0x01;
pub const FT_PAIR_OK: u8 = 0x02;
pub const FT_MANIFEST: u8 = 0x03;
pub const FT_CANCEL: u8 = 0x0A;
pub const FT_APPROVE: u8 = 0x0C;
pub const FT_DECLINE: u8 = 0x0D;
pub const FT_PAUSE: u8 = 0x0E;
pub const FT_RESUME: u8 = 0x0F;
pub const FT_COMPLETE_ACK: u8 = 0x10;
pub const FT_DP_READY: u8 = 0x12;
pub const FT_DELTA_PLAN: u8 = 0x13;

struct SafeDpHandle(*mut DpHandle);
unsafe impl Send for SafeDpHandle {}
unsafe impl Sync for SafeDpHandle {}
impl Drop for SafeDpHandle {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { vaulty_dp_free(self.0) };
            self.0 = std::ptr::null_mut();
        }
    }
}

pub struct SessionCrypto {
    pub key: [u8; 32],
    pub pairing_pin: String,
    cipher: Aes256Gcm,
}

impl SessionCrypto {
    pub fn derive(shared_secret: &[u8; 32], salt: &[u8]) -> Self {
        let hk = Hkdf::<Sha256>::new(Some(salt), shared_secret);
        let mut key = [0u8; 32];
        hk.expand(b"vaulty-aes-256-gcm", &mut key)
            .expect("valid HKDF output len");
        let pin_digest = Sha256::digest(key);
        let pin_int = u32::from_be_bytes([
            pin_digest[0],
            pin_digest[1],
            pin_digest[2],
            pin_digest[3],
        ]) & 0x7FFF_FFFF;
        let pairing_pin = format!("{:06}", pin_int % 1_000_000);
        let cipher = Aes256Gcm::new_from_slice(&key).expect("valid 256-bit key");
        Self {
            key,
            pairing_pin,
            cipher,
        }
    }

    pub fn build_nonce(link_id: u16, counter: u64, is_sender: bool) -> [u8; 12] {
        let mut out = [0u8; 12];
        out[0..2].copy_from_slice(&link_id.to_be_bytes());
        out[2..4].copy_from_slice(&(((counter >> 32) & 0xFFFF) as u16).to_be_bytes());
        out[4..8].copy_from_slice(&((counter & 0xFFFF_FFFF) as u32).to_be_bytes());
        out[8] = if is_sender { 1 } else { 0 };
        out
    }

    pub fn seal(&self, plaintext: &[u8], nonce: &[u8; 12], frame_type: u8) -> VaultResult<Vec<u8>> {
        let mut buf = plaintext.to_vec();
        let tag = self
            .cipher
            .encrypt_in_place_detached(Nonce::from_slice(nonce), &[frame_type], &mut buf)
            .map_err(|_| VaultError::Message("AES-256-GCM encryption failed.".into()))?;
        buf.extend_from_slice(tag.as_slice());
        Ok(buf)
    }

    pub fn open(&self, ct_and_tag: &[u8], nonce: &[u8; 12], frame_type: u8) -> VaultResult<Vec<u8>> {
        if ct_and_tag.len() < 16 {
            return Err(VaultError::Message("Truncated encrypted frame.".into()));
        }
        let split = ct_and_tag.len() - 16;
        let mut buf = ct_and_tag[..split].to_vec();
        let tag = Tag::from_slice(&ct_and_tag[split..]);
        self.cipher
            .decrypt_in_place_detached(Nonce::from_slice(nonce), &[frame_type], &mut buf, tag)
            .map_err(|_| VaultError::Message("Frame authentication failed.".into()))?;
        Ok(buf)
    }
}

pub fn encode_frame(frame_type: u8, nonce: &[u8; 12], payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(HEADER_SIZE + payload.len());
    out.push(MAGIC0);
    out.push(MAGIC1);
    out.push(VERSION);
    out.push(frame_type);
    out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    out.extend_from_slice(nonce);
    out.extend_from_slice(payload);
    out
}

pub async fn read_frame(stream: &mut TcpStream) -> VaultResult<(u8, [u8; 12], Vec<u8>)> {
    let mut hdr = [0u8; HEADER_SIZE];
    stream.read_exact(&mut hdr).await?;
    if hdr[0] != MAGIC0 || hdr[1] != MAGIC1 {
        return Err(VaultError::Message("Invalid VT frame magic bytes.".into()));
    }
    if hdr[2] != VERSION {
        return Err(VaultError::Message(format!(
            "Unsupported VT frame version: {}",
            hdr[2]
        )));
    }
    let ftype = hdr[3];
    let len = u32::from_be_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]) as usize;
    if len > MAX_PAYLOAD {
        return Err(VaultError::Message("Frame payload exceeds limit.".into()));
    }
    let mut nonce = [0u8; 12];
    nonce.copy_from_slice(&hdr[8..20]);
    let mut payload = vec![0u8; len];
    if len > 0 {
        stream.read_exact(&mut payload).await?;
    }
    Ok((ftype, nonce, payload))
}

async fn write_encrypted(
    stream: &mut TcpStream,
    crypto: Option<&SessionCrypto>,
    link_id: u16,
    counter: &mut u64,
    is_sender: bool,
    frame_type: u8,
    plain: &[u8],
) -> VaultResult<()> {
    *counter += 1;
    let nonce = SessionCrypto::build_nonce(link_id, *counter, is_sender);
    let payload = if frame_type == FT_HELLO || frame_type == FT_PAIR_OK || crypto.is_none() {
        plain.to_vec()
    } else {
        crypto.unwrap().seal(plain, &nonce, frame_type)?
    };
    let wire = encode_frame(frame_type, &nonce, &payload);
    stream.write_all(&wire).await?;
    stream.flush().await?;
    Ok(())
}

/// Wire-compatible `TransferManifest` JSON matching Android `TransferManifest.toJson()`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TransferManifest {
    pub transfer_id: String,
    pub file_name: String,
    pub size_bytes: u64,
    pub chunk_size: usize,
    pub total_chunks: usize,
    pub whole_file_sha256: String,
    pub chunk_hashes: Vec<String>,
    pub created_at_ms: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_modified_ms: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sender_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub estimated_max_mbps: Option<f64>,
    #[serde(default)]
    pub mediums: Vec<String>,
}

/// Creates a pairing token URI (`vaulty://ds1?...`) + crisp offline SVG QR code.
pub fn build_pairing_info(device_name: &str, port: u16, custom_host: Option<&str>) -> PairingInfo {
    let (lan, usb) = detect_local_ipv4s();
    let host = custom_host
        .filter(|s| !s.trim().is_empty())
        .map(ToString::to_string)
        .or_else(|| lan.first().cloned())
        .or_else(|| usb.first().cloned())
        .unwrap_or_else(|| "127.0.0.1".into());
    let mut sid = [0u8; 16];
    let mut nonce = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut sid);
    rand::thread_rng().fill_bytes(&mut nonce);
    let exp = (chrono::Utc::now() + chrono::Duration::minutes(3)).timestamp_millis();
    let mut url = url::Url::parse("vaulty://ds1").expect("valid base url");
    url.query_pairs_mut()
        .append_pair("v", "1")
        .append_pair("sid", &hex::encode(sid))
        .append_pair("ip", &host)
        .append_pair("p", &port.to_string())
        .append_pair("exp", &exp.to_string())
        .append_pair("n", &hex::encode(nonce))
        .append_pair("name", device_name);
    let uri = url.to_string();
    let qr_svg = QrCode::new(uri.as_bytes())
        .map(|code| {
            code.render::<svg::Color>()
                .min_dimensions(220, 220)
                .dark_color(svg::Color("#141218"))
                .light_color(svg::Color("#FFFFFF"))
                .build()
        })
        .unwrap_or_default();
    PairingInfo {
        uri,
        qr_svg,
        host,
        port,
        device_name: device_name.to_string(),
        expires_at_ms: exp,
        lan_addresses: lan,
        usb_addresses: usb,
    }
}

pub fn parse_pairing_uri(raw: &str) -> VaultResult<(String, u16, Option<String>)> {
    let url = url::Url::parse(raw.trim())
        .map_err(|_| VaultError::Message("Invalid pairing QR URI.".into()))?;
    if url.scheme() != "vaulty" || url.host_str() != Some("ds1") {
        return Err(VaultError::Message("Not a Vaulty Direct Share QR code.".into()));
    }
    let mut ip = None;
    let mut port = None;
    let mut exp = 0i64;
    let mut name = None;
    for (k, v) in url.query_pairs() {
        match k.as_ref() {
            "ip" => ip = Some(v.into_owned()),
            "p" => port = v.parse::<u16>().ok(),
            "exp" => exp = v.parse::<i64>().unwrap_or(0),
            "name" => name = Some(v.into_owned()),
            _ => {}
        }
    }
    if exp > 0 && chrono::Utc::now().timestamp_millis() >= exp {
        return Err(VaultError::Message("Pairing QR expired. Tap New QR on the receiver.".into()));
    }
    Ok((
        ip.ok_or_else(|| VaultError::Message("Pairing QR missing host IP.".into()))?,
        port.filter(|&p| p > 0)
            .ok_or_else(|| VaultError::Message("Pairing QR missing valid port.".into()))?,
        name,
    ))
}

fn encode_beacon(local_id: &str, name: &str, port: u16, receiving: bool, probe: bool) -> Vec<u8> {
    let caps = detect_capabilities();
    let mut mediums = vec!["wifi"];
    if caps.adb_connected || !caps.usb_addresses.is_empty() {
        mediums.push("usb");
    }
    serde_json::to_vec(&json!({
        "magic": BEACON_MAGIC,
        "id": local_id,
        "name": name,
        "port": port,
        "receiving": receiving,
        "probe": probe,
        "maxMbps": caps.estimated_max_mbps,
        "usb3": caps.has_usb3,
        "cores": caps.cpu_cores,
        "mediums": mediums,
    }))
    .unwrap_or_default()
}

/// On-demand 4-second LAN UDP peer discovery (zero idle background polling).
pub fn scan_lan_peers(
    local_id: &str,
    local_name: &str,
    transfer_port: u16,
    duration_ms: u64,
) -> Vec<TransferPeer> {
    let mut found: HashMap<String, TransferPeer> = HashMap::new();
    let Ok(sock) = UdpSocket::bind(format!("0.0.0.0:{DISCOVERY_PORT}"))
        .or_else(|_| UdpSocket::bind("0.0.0.0:0"))
    else {
        return Vec::new();
    };
    let _ = sock.set_broadcast(true);
    let _ = sock.set_read_timeout(Some(Duration::from_millis(200)));

    let probe = encode_beacon(local_id, local_name, transfer_port, false, true);
    let _ = sock.send_to(&probe, format!("255.255.255.255:{DISCOVERY_PORT}"));
    // Also send subnet broadcasts for interfaces where 255.255.255.255 is filtered.
    let (lan, _) = detect_local_ipv4s();
    for ip in &lan {
        let octets: Vec<&str> = ip.split('.').collect();
        if octets.len() == 4 {
            let bcast = format!("{}.{}.{}.255:{DISCOVERY_PORT}", octets[0], octets[1], octets[2]);
            let _ = sock.send_to(&probe, &bcast);
        }
    }

    let deadline = Instant::now() + Duration::from_millis(duration_ms.clamp(600, 6000));
    let mut buf = [0u8; 4096];
    let mut last_probe = Instant::now();
    while Instant::now() < deadline {
        if last_probe.elapsed() >= Duration::from_millis(1200) {
            let _ = sock.send_to(&probe, format!("255.255.255.255:{DISCOVERY_PORT}"));
            last_probe = Instant::now();
        }
        if let Ok((n, src)) = sock.recv_from(&mut buf) {
            if let Ok(val) = serde_json::from_slice::<Value>(&buf[..n]) {
                if val.get("magic").and_then(|v| v.as_str()) != Some(BEACON_MAGIC) {
                    continue;
                }
                let id = val.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
                if id.is_empty() || id == local_id {
                    continue;
                }
                let peer = TransferPeer {
                    id: id.clone(),
                    name: val.get("name").and_then(|v| v.as_str()).unwrap_or("Vaulty device").into(),
                    host: src.ip().to_string(),
                    port: val.get("port").and_then(|v| v.as_u64()).unwrap_or(DEFAULT_TRANSFER_PORT as u64) as u16,
                    mediums: val
                        .get("mediums")
                        .and_then(|v| v.as_array())
                        .map(|arr| {
                            arr.iter()
                                .filter_map(|x| x.as_str().map(ToString::to_string))
                                .collect()
                        })
                        .unwrap_or_else(|| vec!["wifi".into()]),
                    is_receiving: val.get("receiving").and_then(|v| v.as_bool()).unwrap_or(false),
                    max_estimated_mbps: val.get("maxMbps").and_then(|v| v.as_f64()),
                    has_usb3: val.get("usb3").and_then(|v| v.as_bool()).unwrap_or(false),
                    cpu_cores: val.get("cores").and_then(|v| v.as_u64()).map(|x| x as u32),
                    last_seen_ms: chrono::Utc::now().timestamp_millis(),
                };
                found.insert(id, peer);
            }
        }
    }

    let mut list: Vec<TransferPeer> = found.into_values().collect();
    list.sort_by(|a, b| {
        b.is_receiving
            .cmp(&a.is_receiving)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });
    list
}

fn default_download_dir() -> PathBuf {
    directories::UserDirs::new()
        .and_then(|u| u.download_dir().map(|p| p.join("VaultyReceived")))
        .unwrap_or_else(|| std::env::temp_dir().join("VaultyReceived"))
}

fn unique_dest_path(dir: &Path, raw_name: &str) -> PathBuf {
    let clean = sanitize_filename(raw_name);
    let candidate = dir.join(&clean);
    if !candidate.exists() {
        return candidate;
    }
    let stem = Path::new(&clean)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("file");
    let ext = Path::new(&clean)
        .extension()
        .and_then(|s| s.to_str())
        .map(|e| format!(".{e}"))
        .unwrap_or_default();
    for i in 1..10_000 {
        let next = dir.join(format!("{stem} ({i}){ext}"));
        if !next.exists() {
            return next;
        }
    }
    dir.join(format!("{stem}_{}{ext}", Uuid::new_v4()))
}

fn blake3_file_hex(path: &Path) -> Option<String> {
    let cpath = CString::new(path.to_str()?).ok()?;
    let mut out = [0u8; 32];
    let rc = unsafe { vaulty_blake3_file(cpath.as_ptr(), out.as_mut_ptr()) };
    if rc == 0 {
        Some(hex::encode(out))
    } else {
        None
    }
}

fn format_cancel_msg(local: bool, by: Option<&str>, role: Option<&str>) -> String {
    if local {
        match by {
            Some(n) if !n.is_empty() => format!("Cancelled by you ({n})"),
            _ => "Cancelled by you".into(),
        }
    } else {
        match (by, role) {
            (Some(n), Some(r)) if !n.is_empty() && !r.is_empty() => {
                format!("Cancelled by {n} ({r})")
            }
            (Some(n), _) if !n.is_empty() => format!("Cancelled by {n}"),
            _ => "Cancelled by remote device".into(),
        }
    }
}

fn parse_cancel(plain: &[u8], fallback_role: &str) -> (Option<String>, String) {
    if let Ok(v) = serde_json::from_slice::<Value>(plain) {
        let by = v
            .get("by")
            .and_then(|s| s.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let role = v
            .get("role")
            .and_then(|s| s.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| fallback_role.into());
        (by, role)
    } else {
        (None, fallback_role.into())
    }
}

#[derive(Default)]
struct ActiveControl {
    cancelled: AtomicBool,
    paused: AtomicBool,
    dp: Mutex<Option<Arc<SafeDpHandle>>>,
    cancel_tx: Mutex<Option<mpsc::UnboundedSender<u8>>>,
}

impl ActiveControl {
    fn trigger_cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
        self.paused.store(false, Ordering::Release);
        if let Some(dp) = self.dp.lock().unwrap().as_ref() {
            unsafe { vaulty_dp_cancel(dp.0) };
        }
        if let Some(tx) = self.cancel_tx.lock().unwrap().as_ref() {
            let _ = tx.send(FT_CANCEL);
        }
    }
    fn set_paused(&self, p: bool) {
        self.paused.store(p, Ordering::Release);
        if let Some(dp) = self.dp.lock().unwrap().as_ref() {
            unsafe { vaulty_dp_pause(dp.0, if p { 1 } else { 0 }) };
        }
        if let Some(tx) = self.cancel_tx.lock().unwrap().as_ref() {
            let _ = tx.send(if p { FT_PAUSE } else { FT_RESUME });
        }
    }
}

pub enum TransferEvent {
    Snapshot(TransferSnapshot),
    IncomingApproval(IncomingApproval),
    History(TransferHistoryEntry),
}

pub struct TransferManager {
    pub local_id: String,
    pub receiving: AtomicBool,
    stop_recv: Mutex<Option<oneshot::Sender<()>>>,
    active: Mutex<Option<Arc<ActiveControl>>>,
    pending_approval: Mutex<Option<(String, oneshot::Sender<bool>)>>,
    last_snapshot: Mutex<TransferSnapshot>,
}

impl Default for TransferManager {
    fn default() -> Self {
        Self::new()
    }
}

impl TransferManager {
    pub fn new() -> Self {
        Self {
            local_id: Uuid::new_v4().to_string(),
            receiving: AtomicBool::new(false),
            stop_recv: Mutex::new(None),
            active: Mutex::new(None),
            pending_approval: Mutex::new(None),
            last_snapshot: Mutex::new(TransferSnapshot::default()),
        }
    }

    pub fn last_snapshot(&self) -> TransferSnapshot {
        self.last_snapshot.lock().unwrap().clone()
    }

    pub fn reset_idle(&self) {
        *self.last_snapshot.lock().unwrap() = TransferSnapshot::default();
    }

    pub fn respond_approval(&self, transfer_id: &str, accept: bool) {
        let mut g = self.pending_approval.lock().unwrap();
        if let Some((id, tx)) = g.take() {
            if id == transfer_id {
                let _ = tx.send(accept);
            } else {
                *g = Some((id, tx));
            }
        }
    }

    pub fn cancel_active(&self) {
        if let Some(act) = self.active.lock().unwrap().as_ref() {
            act.trigger_cancel();
        }
    }

    pub fn pause_active(&self, paused: bool) {
        if let Some(act) = self.active.lock().unwrap().as_ref() {
            act.set_paused(paused);
        }
    }

    pub fn stop_receiving(&self) {
        self.receiving.store(false, Ordering::Release);
        self.cancel_active();
        if let Some(tx) = self.stop_recv.lock().unwrap().take() {
            let _ = tx.send(());
        }
        remove_adb_reverse(DEFAULT_TRANSFER_PORT);
    }

    pub async fn start_receiving(
        self: &Arc<Self>,
        device_name: String,
        port: u16,
        output_dir: Option<PathBuf>,
        on_event: Arc<dyn Fn(TransferEvent) + Send + Sync>,
    ) -> VaultResult<PairingInfo> {
        if self.receiving.load(Ordering::Acquire) {
            return Ok(build_pairing_info(&device_name, port, None));
        }
        let listener = TcpListener::bind(("0.0.0.0", port))
            .await
            .map_err(|e| VaultError::Message(format!("Could not bind port {port}: {e}")))?;
        let actual_port = listener.local_addr()?.port();
        let out_dir = output_dir.unwrap_or_else(default_download_dir);
        fs::create_dir_all(&out_dir)?;

        // Automatically expose desktop receiver to any USB-attached Android device via adb reverse.
        let _ = ensure_adb_reverse(actual_port);

        let (stop_tx, mut stop_rx) = oneshot::channel::<()>();
        *self.stop_recv.lock().unwrap() = Some(stop_tx);
        self.receiving.store(true, Ordering::Release);

        // Spawn UDP beacon responder while receiving.
        let local_id = self.local_id.clone();
        let beacon_name = device_name.clone();
        let mgr_beacon = Arc::clone(self);
        std::thread::spawn(move || {
            let sock = UdpSocket::bind(format!("0.0.0.0:{DISCOVERY_PORT}"))
                .or_else(|_| UdpSocket::bind("0.0.0.0:0"));
            if let Ok(s) = sock {
                let _ = s.set_broadcast(true);
                let _ = s.set_read_timeout(Some(Duration::from_millis(500)));
                let mut last_bcast = Instant::now() - Duration::from_secs(5);
                let mut buf = [0u8; 2048];
                while mgr_beacon.receiving.load(Ordering::Acquire) {
                    if last_bcast.elapsed() >= Duration::from_millis(1500) {
                        let pkt = encode_beacon(&local_id, &beacon_name, actual_port, true, false);
                        let _ = s.send_to(&pkt, format!("255.255.255.255:{DISCOVERY_PORT}"));
                        last_bcast = Instant::now();
                    }
                    if let Ok((n, src)) = s.recv_from(&mut buf) {
                        if let Ok(v) = serde_json::from_slice::<Value>(&buf[..n]) {
                            if v.get("magic").and_then(|x| x.as_str()) == Some(BEACON_MAGIC)
                                && v.get("probe").and_then(|x| x.as_bool()) == Some(true)
                            {
                                let reply = encode_beacon(&local_id, &beacon_name, actual_port, true, false);
                                let _ = s.send_to(&reply, src);
                            }
                        }
                    }
                }
            }
        });

        let mgr = Arc::clone(self);
        let dname = device_name.clone();
        let evt = Arc::clone(&on_event);
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = &mut stop_rx => break,
                    accept_res = listener.accept() => {
                        match accept_res {
                            Ok((stream, addr)) => {
                                if mgr.active.lock().unwrap().is_some() {
                                    drop(stream);
                                    continue;
                                }
                                let mgr_conn = Arc::clone(&mgr);
                                let out_c = out_dir.clone();
                                let name_c = dname.clone();
                                let evt_c = Arc::clone(&evt);
                                tokio::spawn(async move {
                                    let _ = mgr_conn.handle_incoming(stream, addr, out_c, name_c, evt_c).await;
                                });
                            }
                            Err(_) => {
                                tokio::time::sleep(Duration::from_millis(100)).await;
                            }
                        }
                    }
                }
            }
            mgr.receiving.store(false, Ordering::Release);
        });

        Ok(build_pairing_info(&device_name, actual_port, None))
    }

    async fn handle_incoming(
        self: &Arc<Self>,
        mut stream: TcpStream,
        addr: SocketAddr,
        out_dir: PathBuf,
        local_name: String,
        on_event: Arc<dyn Fn(TransferEvent) + Send + Sync>,
    ) -> VaultResult<()> {
        let _ = stream.set_nodelay(true);
        let ctrl = Arc::new(ActiveControl::default());
        let (ctrl_tx, mut ctrl_rx) = mpsc::unbounded_channel::<u8>();
        *ctrl.cancel_tx.lock().unwrap() = Some(ctrl_tx);
        *self.active.lock().unwrap() = Some(Arc::clone(&ctrl));
        let emit = |s: TransferSnapshot| {
            *self.last_snapshot.lock().unwrap() = s.clone();
            on_event(TransferEvent::Snapshot(s));
        };

        let started = Instant::now();
        let mut counter = 0u64;
        let medium = if addr.ip().is_loopback() { "USB" } else { "Wi-Fi LAN" }.to_string();

        // 1) Expect HELLO
        let (ft, _, hello_bytes) = read_frame(&mut stream).await?;
        if ft != FT_HELLO {
            *self.active.lock().unwrap() = None;
            return Err(VaultError::Message("Expected HELLO frame.".into()));
        }
        let hello: Value = serde_json::from_slice(&hello_bytes)?;
        let remote_pub_b64 = hello
            .get("pub")
            .and_then(|v| v.as_str())
            .ok_or_else(|| VaultError::Message("Missing peer public key.".into()))?;
        let remote_pub_raw = B64
            .decode(remote_pub_b64)
            .map_err(|_| VaultError::Message("Invalid peer public key.".into()))?;
        if remote_pub_raw.len() != 32 {
            *self.active.lock().unwrap() = None;
            return Err(VaultError::Message("Peer public key must be 32 bytes.".into()));
        }
        let encrypt_chunks = !hello.get("turbo").and_then(|v| v.as_bool()).unwrap_or(false);
        let peer_dp = hello.get("dp").and_then(|v| v.as_u64()).unwrap_or(0);
        let peer_delta = hello.get("delta").and_then(|v| v.as_bool()).unwrap_or(false);
        let sender_name = hello
            .get("name")
            .and_then(|v| v.as_str())
            .unwrap_or("Vaulty sender")
            .to_string();

        let mut rp = [0u8; 32];
        rp.copy_from_slice(&remote_pub_raw);
        let local_secret = EphemeralSecret::random_from_rng(rand::thread_rng());
        let local_pub = PublicKey::from(&local_secret);
        let shared = local_secret.diffie_hellman(&PublicKey::from(rp));
        let crypto = SessionCrypto::derive(shared.as_bytes(), b"vaulty-transfer-v1");

        let pair_ok = serde_json::to_vec(&json!({
            "v": VERSION,
            "pub": B64.encode(local_pub.as_bytes()),
            "name": local_name,
            "dp": 3,
            "delta": true,
            "codecs": ["raw", "zlib", "lz4"],
        }))?;
        write_encrypted(&mut stream, None, 1, &mut counter, false, FT_PAIR_OK, &pair_ok).await?;

        // 2) Expect MANIFEST
        let (mft, mnonce, mpayload) = read_frame(&mut stream).await?;
        let mplain = crypto.open(&mpayload, &mnonce, mft)?;
        if mft != FT_MANIFEST {
            *self.active.lock().unwrap() = None;
            return Err(VaultError::Message("Expected MANIFEST frame.".into()));
        }
        let manifest: TransferManifest = serde_json::from_slice(&mplain)?;
        let caps = detect_capabilities();

        // 3) Request user approval in UI
        let (app_tx, app_rx) = oneshot::channel::<bool>();
        *self.pending_approval.lock().unwrap() = Some((manifest.transfer_id.clone(), app_tx));
        emit(TransferSnapshot {
            state: "waitingApproval".into(),
            file_name: Some(manifest.file_name.clone()),
            total_bytes: manifest.size_bytes,
            total_chunks: manifest.total_chunks,
            pairing_pin: Some(crypto.pairing_pin.clone()),
            stage_index: 2,
            stage_title: Some("Incoming file approval".into()),
            stage_detail: Some(format!("From {sender_name} · Verify PIN {}", crypto.pairing_pin)),
            mediums: vec![medium.clone()],
            ..Default::default()
        });
        on_event(TransferEvent::IncomingApproval(IncomingApproval {
            transfer_id: manifest.transfer_id.clone(),
            sender_name: sender_name.clone(),
            file_name: manifest.file_name.clone(),
            size_bytes: manifest.size_bytes,
            mediums: if manifest.mediums.is_empty() {
                vec![medium.clone()]
            } else {
                manifest.mediums.clone()
            },
            pairing_pin: crypto.pairing_pin.clone(),
            estimated_secs: if caps.estimated_max_mbps > 0.0 {
                Some(((manifest.size_bytes as f64) / (caps.estimated_max_mbps * 1024.0 * 1024.0)).ceil() as u64)
            } else {
                None
            },
        }));

        let approved = tokio::select! {
            r = app_rx => r.unwrap_or(false),
            _ = tokio::time::sleep(Duration::from_secs(60)) => false,
        };
        if !approved || ctrl.cancelled.load(Ordering::Acquire) {
            let is_cancel = ctrl.cancelled.load(Ordering::Acquire);
            let ftype = if is_cancel { FT_CANCEL } else { FT_DECLINE };
            let payload = if is_cancel {
                serde_json::to_vec(&json!({"by": local_name, "role": "receiver"})).unwrap_or_default()
            } else {
                Vec::new()
            };
            let _ = write_encrypted(&mut stream, Some(&crypto), 1, &mut counter, false, ftype, &payload).await;
            emit(TransferSnapshot {
                state: if is_cancel { "cancelled" } else { "declined" }.into(),
                file_name: Some(manifest.file_name.clone()),
                total_bytes: manifest.size_bytes,
                pairing_pin: Some(crypto.pairing_pin.clone()),
                error: Some(if is_cancel {
                    format_cancel_msg(true, Some(&local_name), None)
                } else {
                    "Rejected by you".into()
                }),
                stage_index: 2,
                stage_title: Some(if is_cancel { "Cancelled" } else { "Rejected" }.into()),
                ..Default::default()
            });
            *self.active.lock().unwrap() = None;
            return Ok(());
        }

        // Check if an existing base file exists for automatic FastCDC delta sync!
        let clean_name = sanitize_filename(&manifest.file_name);
        let existing_base = out_dir.join(&clean_name);
        let mut sig_b64: Option<String> = None;
        let use_delta_candidate = peer_delta
            && peer_dp >= 3
            && manifest.size_bytes >= 4 * 1024 * 1024
            && existing_base.is_file();
        if use_delta_candidate {
            let sig_path = std::env::temp_dir().join(format!("vaulty_rx_sig_{}.vcd1", Uuid::new_v4()));
            if let (Ok(c_base), Ok(c_sig)) = (
                CString::new(existing_base.to_string_lossy().as_ref()),
                CString::new(sig_path.to_string_lossy().as_ref()),
            ) {
                let count = unsafe { vaulty_fastcdc_signature(c_base.as_ptr(), 64 * 1024, c_sig.as_ptr()) };
                if count > 0 {
                    if let Ok(sig_bytes) = fs::read(&sig_path) {
                        sig_b64 = Some(B64.encode(sig_bytes));
                    }
                }
            }
            let _ = fs::remove_file(&sig_path);
        }

        let approve_payload = match &sig_b64 {
            Some(b64) => serde_json::to_vec(&json!({ "deltaSigB64": b64 })).unwrap_or_default(),
            None => Vec::new(),
        };
        write_encrypted(&mut stream, Some(&crypto), 1, &mut counter, false, FT_APPROVE, &approve_payload).await?;

        // Check for optional FT_DELTA_PLAN from sender
        let dest_path = unique_dest_path(&out_dir, &manifest.file_name);
        let mut delta_patch_path: Option<PathBuf> = None;
        let mut expected_blake3: Option<String> = None;
        let mut dp_file_size = manifest.size_bytes;
        let mut dp_chunk_size = manifest.chunk_size;
        let mut dp_total_chunks = manifest.total_chunks;
        let mut reused_pct: Option<f64> = None;

        if sig_b64.is_some() {
            if let Ok(Ok((dft, dnonce, dpay))) =
                tokio::time::timeout(Duration::from_secs(10), read_frame(&mut stream)).await
            {
                if let Ok(dplain) = crypto.open(&dpay, &dnonce, dft) {
                    if dft == FT_DELTA_PLAN {
                        if let Ok(dv) = serde_json::from_slice::<Value>(&dplain) {
                            if dv.get("use").and_then(|v| v.as_bool()) == Some(true) {
                                dp_file_size = dv.get("patchSize").and_then(|v| v.as_u64()).unwrap_or(manifest.size_bytes);
                                dp_chunk_size = dv.get("chunkSize").and_then(|v| v.as_u64()).unwrap_or(manifest.chunk_size as u64) as usize;
                                dp_total_chunks = dv.get("totalChunks").and_then(|v| v.as_u64()).unwrap_or(manifest.total_chunks as u64) as usize;
                                expected_blake3 = dv.get("srcBlake3").and_then(|v| v.as_str()).map(ToString::to_string);
                                reused_pct = dv.get("reusedPct").and_then(|v| v.as_f64());
                                delta_patch_path = Some(out_dir.join(format!(".vaulty_delta_{}.vdpd", Uuid::new_v4())));
                            }
                        }
                    } else if dft == FT_CANCEL {
                        let (by, role) = parse_cancel(&dplain, "sender");
                        emit(TransferSnapshot {
                            state: "cancelled".into(),
                            file_name: Some(manifest.file_name.clone()),
                            total_bytes: manifest.size_bytes,
                            error: Some(format_cancel_msg(false, by.as_deref(), Some(&role))),
                            stage_index: 3,
                            ..Default::default()
                        });
                        *self.active.lock().unwrap() = None;
                        return Ok(());
                    }
                }
            }
        }

        let dp_target = delta_patch_path.clone().unwrap_or_else(|| dest_path.clone());
        let c_dest = CString::new(dp_target.to_string_lossy().as_ref())
            .map_err(|_| VaultError::Message("Invalid destination path.".into()))?;
        let mut dp_port = 0u16;
        let sock_buf = (caps.recommended_socket_buf_mb as i32) * 1024 * 1024;
        let dp_raw = unsafe {
            vaulty_dp_recv_start(
                c_dest.as_ptr(),
                dp_file_size,
                dp_chunk_size,
                dp_total_chunks,
                crypto.key.as_ptr(),
                if encrypt_chunks { 1 } else { 0 },
                std::ptr::null(),
                0,
                caps.recommended_streams.max(4),
                sock_buf,
                &mut dp_port,
            )
        };
        if dp_raw.is_null() || dp_port == 0 {
            *self.active.lock().unwrap() = None;
            return Err(VaultError::Message("Failed to start Rust data plane receiver.".into()));
        }
        let dp = Arc::new(SafeDpHandle(dp_raw));
        *ctrl.dp.lock().unwrap() = Some(Arc::clone(&dp));
        let _ = ensure_adb_reverse(dp_port);

        let dp_ready = serde_json::to_vec(&json!({ "port": dp_port }))?;
        write_encrypted(&mut stream, Some(&crypto), 1, &mut counter, false, FT_DP_READY, &dp_ready).await?;

        let stream_sw = Instant::now();
        let mut peak_bps = 0.0f64;
        let mut final_err: Option<String> = None;
        let mut final_state = "completed";
        let mut remote_cancelled_by: Option<String> = None;
        let mut last_bytes = 0u64;
        let mut last_wire = 0u64;
        let mut last_retries = 0u64;
        let mut last_hedges = 0u64;

        let mut poll = tokio::time::interval(Duration::from_millis(80));
        loop {
            tokio::select! {
                Some(cmd) = ctrl_rx.recv() => {
                    if cmd == FT_CANCEL {
                        let p = serde_json::to_vec(&json!({"by": local_name, "role": "receiver"})).unwrap_or_default();
                        let _ = write_encrypted(&mut stream, Some(&crypto), 1, &mut counter, false, FT_CANCEL, &p).await;
                        tokio::time::sleep(Duration::from_millis(350)).await;
                        final_state = "cancelled";
                        final_err = Some(format_cancel_msg(true, Some(&local_name), None));
                        break;
                    } else if cmd == FT_PAUSE {
                        let _ = write_encrypted(&mut stream, Some(&crypto), 1, &mut counter, false, FT_PAUSE, &[]).await;
                    } else if cmd == FT_RESUME {
                        let _ = write_encrypted(&mut stream, Some(&crypto), 1, &mut counter, false, FT_RESUME, &[]).await;
                    }
                }
                res = read_frame(&mut stream) => {
                    if let Ok((ftype, nonce, payload)) = res {
                        if let Ok(plain) = crypto.open(&payload, &nonce, ftype) {
                            if ftype == FT_CANCEL {
                                let (by, role) = parse_cancel(&plain, "sender");
                                remote_cancelled_by = by.clone();
                                unsafe { vaulty_dp_cancel(dp.0) };
                                final_state = "cancelled";
                                final_err = Some(format_cancel_msg(false, by.as_deref(), Some(&role)));
                                break;
                            } else if ftype == FT_PAUSE {
                                unsafe { vaulty_dp_pause(dp.0, 1) };
                            } else if ftype == FT_RESUME {
                                unsafe { vaulty_dp_pause(dp.0, 0) };
                            }
                        }
                    }
                }
                _ = poll.tick() => {
                    let mut st = DpStats::default();
                    unsafe { vaulty_dp_status(dp.0, &mut st) };
                    last_bytes = st.bytes_done;
                    last_wire = st.wire_bytes;
                    last_retries = st.retries;
                    last_hedges = st.hedges;
                    let secs = stream_sw.elapsed().as_secs_f64().max(0.05);
                    let bps = (st.bytes_done as f64) / secs;
                    if bps > peak_bps { peak_bps = bps; }
                    if st.state == STATE_COMPLETED {
                        break;
                    }
                    if st.state == STATE_CANCELLED {
                        final_state = "cancelled";
                        final_err = Some(format_cancel_msg(true, Some(&local_name), None));
                        break;
                    }
                    if st.state == STATE_FAILED {
                        final_state = "failed";
                        final_err = Some(format!("Data plane failed (code {}).", st.error_code));
                        break;
                    }
                    emit(TransferSnapshot {
                        state: if st.state == STATE_PAUSED { "paused" } else { "transferring" }.into(),
                        file_name: Some(manifest.file_name.clone()),
                        total_bytes: dp_file_size,
                        transferred_bytes: st.bytes_done,
                        completed_chunks: st.chunks_done as usize,
                        total_chunks: dp_total_chunks,
                        aggregate_speed_bps: bps,
                        peak_speed_bps: peak_bps,
                        wire_bytes: st.wire_bytes,
                        hedged_chunks: st.hedges,
                        retried_chunks: st.retries,
                        pairing_pin: Some(crypto.pairing_pin.clone()),
                        stage_index: 3,
                        stage_title: Some("Receiving chunks…".into()),
                        stage_detail: Some(format!(
                            "{} · Rust Data Plane v3.1 · Next: Verify & save",
                            if encrypt_chunks { "AES-256-GCM" } else { "Turbo raw" }
                        )),
                        mediums: vec![medium.clone()],
                        delta_reused_pct: reused_pct,
                        engine_mode: Some(if encrypt_chunks { "AES-256-GCM" } else { "Turbo" }.into()),
                        ..Default::default()
                    });
                }
            }
        }

        remove_adb_reverse(dp_port);
        drop(dp);
        *ctrl.dp.lock().unwrap() = None;

        // Reconstruct FastCDC delta if used, then verify integrity and send completeAck!
        if final_state == "completed" {
            emit(TransferSnapshot {
                state: "verifying".into(),
                file_name: Some(manifest.file_name.clone()),
                total_bytes: manifest.size_bytes,
                transferred_bytes: manifest.size_bytes,
                completed_chunks: manifest.total_chunks,
                total_chunks: manifest.total_chunks,
                pairing_pin: Some(crypto.pairing_pin.clone()),
                stage_index: 4,
                stage_title: Some("Verifying & saving…".into()),
                stage_detail: Some(if delta_patch_path.is_some() {
                    "Applying FastCDC delta patch + BLAKE3 check".into()
                } else {
                    "Confirming file integrity & flushing to disk".into()
                }),
                ..Default::default()
            });
            if let Some(patch_path) = delta_patch_path.as_ref() {
                let c_base = CString::new(existing_base.to_string_lossy().as_ref()).unwrap();
                let c_patch = CString::new(patch_path.to_string_lossy().as_ref()).unwrap();
                let c_out = CString::new(dest_path.to_string_lossy().as_ref()).unwrap();
                let rc = unsafe {
                    vaulty_fastcdc_apply_delta(c_base.as_ptr(), c_patch.as_ptr(), c_out.as_ptr())
                };
                let _ = fs::remove_file(patch_path);
                if rc != 0 {
                    final_state = "failed";
                    final_err = Some(format!("FastCDC delta apply failed ({rc})."));
                } else if let Some(exp) = expected_blake3.as_deref() {
                    if blake3_file_hex(&dest_path).as_deref() != Some(exp) {
                        final_state = "failed";
                        final_err = Some("BLAKE3 integrity check mismatch after delta apply.".into());
                    }
                }
            }
            let ack_status: u8 = if final_state == "completed" { 0 } else { 1 };
            let mut ack = [0u8; 5];
            ack[4] = ack_status;
            let _ = write_encrypted(&mut stream, Some(&crypto), 1, &mut counter, false, FT_COMPLETE_ACK, &ack).await;
        } else {
            let _ = fs::remove_file(&dp_target);
        }

        let elapsed_ms = started.elapsed().as_millis() as u64;
        let final_snap = TransferSnapshot {
            state: final_state.into(),
            file_name: Some(manifest.file_name.clone()),
            total_bytes: manifest.size_bytes,
            transferred_bytes: if final_state == "completed" { manifest.size_bytes } else { last_bytes },
            completed_chunks: if final_state == "completed" { manifest.total_chunks } else { 0 },
            total_chunks: manifest.total_chunks,
            aggregate_speed_bps: if elapsed_ms > 0 { (manifest.size_bytes as f64) / (elapsed_ms as f64 / 1000.0) } else { 0.0 },
            peak_speed_bps: peak_bps,
            wire_bytes: last_wire,
            hedged_chunks: last_hedges,
            retried_chunks: last_retries,
            pairing_pin: Some(crypto.pairing_pin),
            error: final_err,
            output_path: if final_state == "completed" { Some(dest_path.to_string_lossy().into_owned()) } else { None },
            stage_index: if final_state == "completed" { 5 } else { 3 },
            stage_title: Some(if final_state == "completed" { "Verified & saved" } else { "Ended" }.into()),
            stage_detail: if final_state == "completed" {
                Some("All chunks verified & written cleanly".into())
            } else {
                None
            },
            cancelled_by: remote_cancelled_by,
            elapsed_ms,
            mediums: vec![medium.clone()],
            delta_reused_pct: reused_pct,
            engine_mode: Some(if encrypt_chunks { "AES-256-GCM" } else { "Turbo" }.into()),
        };
        emit(final_snap.clone());
        on_event(TransferEvent::History(TransferHistoryEntry {
            file_name: manifest.file_name,
            size_bytes: manifest.size_bytes,
            direction: "received".into(),
            status: final_state.into(),
            duration_ms: elapsed_ms,
            peak_bps,
            mediums: vec![medium],
            at: now_iso(),
        }));
        *self.active.lock().unwrap() = None;
        Ok(())
    }

    pub async fn send_file(
        self: &Arc<Self>,
        file_path: String,
        host: String,
        port: u16,
        sender_name: String,
        config: TransferConfig,
        on_event: Arc<dyn Fn(TransferEvent) + Send + Sync>,
    ) -> VaultResult<TransferSnapshot> {
        let src = PathBuf::from(&file_path);
        let file_size = fs::metadata(&src)?.len();
        let file_name = src
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("file")
            .to_string();
        let chunk_size = 1024 * 1024usize;
        let total_chunks = ((file_size as usize) + chunk_size - 1).max(1) / chunk_size;
        let caps = detect_capabilities();

        let ctrl = Arc::new(ActiveControl::default());
        let (ctrl_tx, mut ctrl_rx) = mpsc::unbounded_channel::<u8>();
        *ctrl.cancel_tx.lock().unwrap() = Some(ctrl_tx);
        *self.active.lock().unwrap() = Some(Arc::clone(&ctrl));
        let emit = |s: TransferSnapshot| {
            *self.last_snapshot.lock().unwrap() = s.clone();
            on_event(TransferEvent::Snapshot(s));
        };

        let started = Instant::now();
        let mut active_mediums = Vec::new();
        let mut dp_hosts = Vec::new();
        let mut forwarded_ports = Vec::new();

        emit(TransferSnapshot {
            state: "preparing".into(),
            file_name: Some(file_name.clone()),
            total_bytes: file_size,
            total_chunks,
            stage_index: 0,
            stage_title: Some("Connecting to receiver…".into()),
            stage_detail: Some(format!("Probing {host}:{port} over Wi-Fi / USB · Next: X25519 handshake")),
            ..Default::default()
        });

        // Probe USB ADB tunnel simultaneously when enabled and a device is plugged in.
        let mut primary_stream: Option<TcpStream> = None;
        let mut usb_control = false;
        if config.usb_enabled && caps.adb_connected && host != "127.0.0.1" {
            let local_fwd_port = 45799u16;
            if ensure_adb_forward(local_fwd_port, port) {
                forwarded_ports.push(local_fwd_port);
                if let Ok(Ok(_)) = tokio::time::timeout(
                    Duration::from_millis(900),
                    TcpStream::connect(("127.0.0.1", local_fwd_port)),
                )
                .await
                {
                    dp_hosts.push("127.0.0.1".to_string());
                    active_mediums.push("USB".to_string());
                }
            }
        }
        if config.wifi_enabled || host == "127.0.0.1" {
            for attempt in 0..3 {
                if attempt > 0 {
                    tokio::time::sleep(Duration::from_millis(if attempt == 1 { 450 } else { 900 })).await;
                }
                match tokio::time::timeout(Duration::from_secs(3), TcpStream::connect((host.as_str(), port))).await {
                    Ok(Ok(s)) => {
                        primary_stream = Some(s);
                        if host == "127.0.0.1" {
                            usb_control = true;
                            active_mediums.push("USB".into());
                        } else {
                            active_mediums.push("Wi-Fi LAN".into());
                        }
                        dp_hosts.insert(0, host.clone());
                        break;
                    }
                    Ok(Err(_)) | Err(_) if attempt == 2 => {}
                    _ => {}
                }
            }
        }
        if primary_stream.is_none() && !forwarded_ports.is_empty() {
            let fwd = forwarded_ports[0];
            if let Ok(Ok(s)) = tokio::time::timeout(Duration::from_secs(2), TcpStream::connect(("127.0.0.1", fwd))).await {
                primary_stream = Some(s);
                usb_control = true;
            }
        }

        let Some(mut stream) = primary_stream else {
            for p in forwarded_ports { remove_adb_forward(p); }
            let err_msg = format!("Could not connect to {host}:{port}. Ensure both devices share Wi-Fi/LAN or USB cable and the receiver is open.");
            let snap = TransferSnapshot {
                state: "failed".into(),
                file_name: Some(file_name),
                total_bytes: file_size,
                error: Some(err_msg.clone()),
                stage_index: 0,
                stage_title: Some("Connection failed".into()),
                ..Default::default()
            };
            emit(snap);
            *self.active.lock().unwrap() = None;
            return Err(VaultError::Message(err_msg));
        };
        let _ = stream.set_nodelay(true);
        let mut counter = 0u64;

        // 1) X25519 HELLO
        let local_secret = EphemeralSecret::random_from_rng(rand::thread_rng());
        let local_pub = PublicKey::from(&local_secret);
        let hello = serde_json::to_vec(&json!({
            "v": VERSION,
            "pub": B64.encode(local_pub.as_bytes()),
            "name": sender_name,
            "turbo": config.turbo_wire_speed,
            "dp": 3,
            "delta": file_size >= 4 * 1024 * 1024,
            "codecs": ["raw", "zlib", "lz4"],
        }))?;
        write_encrypted(&mut stream, None, 1, &mut counter, true, FT_HELLO, &hello).await?;
        let (pft, _, pbytes) = tokio::time::timeout(Duration::from_secs(10), read_frame(&mut stream))
            .await
            .map_err(|_| VaultError::Message("Peer handshake timed out.".into()))??;
        if pft != FT_PAIR_OK {
            *self.active.lock().unwrap() = None;
            return Err(VaultError::Message("Unexpected handshake response.".into()));
        }
        let pair_val: Value = serde_json::from_slice(&pbytes)?;
        let remote_pub_raw = B64
            .decode(pair_val.get("pub").and_then(|v| v.as_str()).unwrap_or(""))
            .map_err(|_| VaultError::Message("Invalid receiver public key.".into()))?;
        let mut rp = [0u8; 32];
        rp.copy_from_slice(&remote_pub_raw);
        let shared = local_secret.diffie_hellman(&PublicKey::from(rp));
        let crypto = SessionCrypto::derive(shared.as_bytes(), b"vaulty-transfer-v1");
        let peer_dp = pair_val.get("dp").and_then(|v| v.as_u64()).unwrap_or(0);

        // 2) Send streaming manifest (chunk_hashes omitted -> inline XXH3-64/fast hash on wire)
        let manifest = TransferManifest {
            transfer_id: Uuid::new_v4().to_string(),
            file_name: file_name.clone(),
            size_bytes: file_size,
            chunk_size,
            total_chunks,
            whole_file_sha256: "STREAMING".into(),
            chunk_hashes: Vec::new(),
            created_at_ms: chrono::Utc::now().timestamp_millis(),
            source_modified_ms: None,
            sender_name: Some(sender_name.clone()),
            estimated_max_mbps: Some(caps.estimated_max_mbps),
            mediums: active_mediums.clone(),
        };
        write_encrypted(
            &mut stream,
            Some(&crypto),
            1,
            &mut counter,
            true,
            FT_MANIFEST,
            &serde_json::to_vec(&manifest)?,
        )
        .await?;

        emit(TransferSnapshot {
            state: "waitingApproval".into(),
            file_name: Some(file_name.clone()),
            total_bytes: file_size,
            total_chunks,
            pairing_pin: Some(crypto.pairing_pin.clone()),
            stage_index: 2,
            stage_title: Some("Waiting for receiver approval…".into()),
            stage_detail: Some(format!("Confirm PIN {} on receiver device", crypto.pairing_pin)),
            mediums: active_mediums.clone(),
            ..Default::default()
        });

        // 3) Wait for APPROVE / DECLINE / CANCEL
        let mut delta_sig_b64: Option<String> = None;
        let approved_res = tokio::select! {
            Some(cmd) = ctrl_rx.recv() => {
                if cmd == FT_CANCEL {
                    let p = serde_json::to_vec(&json!({"by": sender_name, "role": "sender"})).unwrap_or_default();
                    let _ = write_encrypted(&mut stream, Some(&crypto), 1, &mut counter, true, FT_CANCEL, &p).await;
                    tokio::time::sleep(Duration::from_millis(300)).await;
                }
                Ok::<_, VaultError>(None)
            }
            r = tokio::time::timeout(Duration::from_secs(60), read_frame(&mut stream)) => {
                match r {
                    Ok(Ok((ft, nonce, pay))) => {
                        let plain = crypto.open(&pay, &nonce, ft)?;
                        Ok(Some((ft, plain)))
                    }
                    Ok(Err(e)) => Err(e),
                    Err(_) => Err(VaultError::Message("Receiver did not respond in time.".into())),
                }
            }
        }?;

        match approved_res {
            Some((FT_APPROVE, plain)) => {
                if let Ok(v) = serde_json::from_slice::<Value>(&plain) {
                    delta_sig_b64 = v.get("deltaSigB64").and_then(|s| s.as_str()).map(ToString::to_string);
                }
            }
            Some((FT_DECLINE, _)) => {
                for p in forwarded_ports { remove_adb_forward(p); }
                let snap = TransferSnapshot {
                    state: "declined".into(),
                    file_name: Some(file_name),
                    total_bytes: file_size,
                    pairing_pin: Some(crypto.pairing_pin),
                    error: Some("Receiver rejected the file.".into()),
                    stage_index: 2,
                    ..Default::default()
                };
                emit(snap.clone());
                *self.active.lock().unwrap() = None;
                return Ok(snap);
            }
            Some((FT_CANCEL, plain)) => {
                for p in forwarded_ports { remove_adb_forward(p); }
                let (by, role) = parse_cancel(&plain, "receiver");
                let snap = TransferSnapshot {
                    state: "cancelled".into(),
                    file_name: Some(file_name),
                    total_bytes: file_size,
                    pairing_pin: Some(crypto.pairing_pin),
                    error: Some(format_cancel_msg(false, by.as_deref(), Some(&role))),
                    cancelled_by: by,
                    stage_index: 2,
                    ..Default::default()
                };
                emit(snap.clone());
                *self.active.lock().unwrap() = None;
                return Ok(snap);
            }
            _ => {
                for p in forwarded_ports { remove_adb_forward(p); }
                let snap = TransferSnapshot {
                    state: "cancelled".into(),
                    file_name: Some(file_name),
                    total_bytes: file_size,
                    pairing_pin: Some(crypto.pairing_pin),
                    error: Some(format_cancel_msg(true, Some(&sender_name), None)),
                    stage_index: 2,
                    ..Default::default()
                };
                emit(snap.clone());
                *self.active.lock().unwrap() = None;
                return Ok(snap);
            }
        }

        // 4) Optional FastCDC delta planning
        let mut dp_src_path = src.clone();
        let mut dp_file_size = file_size;
        let mut dp_total_chunks = total_chunks;
        let mut temp_sig: Option<PathBuf> = None;
        let mut temp_patch: Option<PathBuf> = None;
        let mut delta_used = false;
        let mut reused_pct: Option<f64> = None;

        if let Some(b64) = delta_sig_b64 {
            let mut sent_plan = false;
            if let Ok(sig_bytes) = B64.decode(b64) {
                let sp = std::env::temp_dir().join(format!("vaulty_sig_{}.vcd1", Uuid::new_v4()));
                let pp = std::env::temp_dir().join(format!("vaulty_patch_{}.vdpd", Uuid::new_v4()));
                if fs::write(&sp, sig_bytes).is_ok() {
                    let mut stats = DeltaStats::default();
                    let c_src = CString::new(src.to_string_lossy().as_ref()).unwrap();
                    let c_sig = CString::new(sp.to_string_lossy().as_ref()).unwrap();
                    let c_patch = CString::new(pp.to_string_lossy().as_ref()).unwrap();
                    let rc = unsafe {
                        vaulty_fastcdc_plan_delta(c_src.as_ptr(), c_sig.as_ptr(), c_patch.as_ptr(), &mut stats)
                    };
                    if rc == 0 && stats.patch_bytes > 0 && stats.patch_bytes < (file_size * 7) / 10 {
                        if let Some(src_b3) = blake3_file_hex(&src) {
                            dp_src_path = pp.clone();
                            dp_file_size = stats.patch_bytes;
                            dp_total_chunks = ((stats.patch_bytes as usize) + chunk_size - 1).max(1) / chunk_size;
                            delta_used = true;
                            let rpct = if file_size > 0 {
                                ((stats.reused_bytes as f64) / (file_size as f64)) * 100.0
                            } else {
                                0.0
                            };
                            reused_pct = Some(rpct);
                            let plan = serde_json::to_vec(&json!({
                                "use": true,
                                "patchSize": dp_file_size,
                                "chunkSize": chunk_size,
                                "totalChunks": dp_total_chunks,
                                "srcBlake3": src_b3,
                                "reusedPct": rpct,
                            }))?;
                            write_encrypted(&mut stream, Some(&crypto), 1, &mut counter, true, FT_DELTA_PLAN, &plan).await?;
                            sent_plan = true;
                        }
                    }
                    temp_sig = Some(sp);
                    temp_patch = Some(pp);
                }
            }
            if !sent_plan {
                let p = serde_json::to_vec(&json!({"use": false}))?;
                let _ = write_encrypted(&mut stream, Some(&crypto), 1, &mut counter, true, FT_DELTA_PLAN, &p).await;
            }
        }

        // 5) Wait for receiver FT_DP_READY port
        let (dft, dnonce, dpay) = tokio::time::timeout(Duration::from_secs(10), read_frame(&mut stream))
            .await
            .map_err(|_| VaultError::Message("Receiver data plane timed out.".into()))??;
        let dplain = crypto.open(&dpay, &dnonce, dft)?;
        if dft != FT_DP_READY {
            *self.active.lock().unwrap() = None;
            return Err(VaultError::Message("Receiver did not expose Rust Data Plane.".into()));
        }
        let dp_val: Value = serde_json::from_slice(&dplain)?;
        let dp_port = dp_val
            .get("port")
            .and_then(|v| v.as_u64())
            .ok_or_else(|| VaultError::Message("Missing data plane port.".into()))? as u16;

        // Forward receiver's ephemeral DP port over USB if ADB device is attached!
        if (usb_control || active_mediums.iter().any(|m| m == "USB")) && caps.adb_connected {
            if ensure_adb_forward(dp_port, dp_port) {
                forwarded_ports.push(dp_port);
                if !dp_hosts.iter().any(|h| h == "127.0.0.1") {
                    dp_hosts.push("127.0.0.1".into());
                }
            }
        }
        if dp_hosts.is_empty() {
            dp_hosts.push(host.clone());
        }
        let host_csv = dp_hosts.join(",");
        let c_src = CString::new(dp_src_path.to_string_lossy().as_ref()).unwrap();
        let c_host = CString::new(host_csv.as_str()).unwrap();
        let stream_count = if dp_hosts.len() > 1 {
            (dp_hosts.len() as u32 * 3).clamp(4, 6)
        } else {
            config.parallel_streams.clamp(2, 6)
        };
        let per_inflight = ((config.max_inflight_mb as usize * 1024 * 1024) / (stream_count as usize * chunk_size)).clamp(2, 6) as u32;
        let comp_mode: i32 = if !delta_used && config.auto_compress {
            let base_mode = if caps.estimated_max_mbps < 25.0 && peer_dp >= 2 { 2 } else { 1 };
            if peer_dp >= 3 { base_mode | 0x100 } else { base_mode }
        } else if peer_dp >= 3 {
            0x100
        } else {
            0
        };
        let sock_buf = (caps.recommended_socket_buf_mb as i32) * 1024 * 1024;
        let dp_raw = unsafe {
            vaulty_dp_send_start(
                c_src.as_ptr(),
                c_host.as_ptr(),
                dp_port,
                dp_file_size,
                chunk_size,
                dp_total_chunks,
                crypto.key.as_ptr(),
                if config.turbo_wire_speed { 0 } else { 1 },
                comp_mode,
                std::ptr::null(),
                0,
                stream_count,
                per_inflight,
                sock_buf,
            )
        };
        if dp_raw.is_null() {
            for p in forwarded_ports { remove_adb_forward(p); }
            *self.active.lock().unwrap() = None;
            return Err(VaultError::Message("Failed to start Rust data plane sender.".into()));
        }
        let dp = Arc::new(SafeDpHandle(dp_raw));
        *ctrl.dp.lock().unwrap() = Some(Arc::clone(&dp));

        let stream_sw = Instant::now();
        let mut peak_bps = 0.0f64;
        let mut final_state = "completed";
        let mut final_err: Option<String> = None;
        let mut remote_cancelled_by: Option<String> = None;
        let mut last_bytes = 0u64;
        let mut last_wire = 0u64;
        let mut last_retries = 0u64;
        let mut last_hedges = 0u64;
        let mut poll = tokio::time::interval(Duration::from_millis(80));

        loop {
            tokio::select! {
                Some(cmd) = ctrl_rx.recv() => {
                    if cmd == FT_CANCEL {
                        let p = serde_json::to_vec(&json!({"by": sender_name, "role": "sender"})).unwrap_or_default();
                        let _ = write_encrypted(&mut stream, Some(&crypto), 1, &mut counter, true, FT_CANCEL, &p).await;
                        tokio::time::sleep(Duration::from_millis(350)).await;
                        final_state = "cancelled";
                        final_err = Some(format_cancel_msg(true, Some(&sender_name), None));
                        break;
                    } else if cmd == FT_PAUSE {
                        let _ = write_encrypted(&mut stream, Some(&crypto), 1, &mut counter, true, FT_PAUSE, &[]).await;
                    } else if cmd == FT_RESUME {
                        let _ = write_encrypted(&mut stream, Some(&crypto), 1, &mut counter, true, FT_RESUME, &[]).await;
                    }
                }
                res = read_frame(&mut stream) => {
                    if let Ok((ftype, nonce, pay)) = res {
                        if let Ok(plain) = crypto.open(&pay, &nonce, ftype) {
                            if ftype == FT_CANCEL {
                                let (by, role) = parse_cancel(&plain, "receiver");
                                remote_cancelled_by = by.clone();
                                unsafe { vaulty_dp_cancel(dp.0) };
                                final_state = "cancelled";
                                final_err = Some(format_cancel_msg(false, by.as_deref(), Some(&role)));
                                break;
                            } else if ftype == FT_PAUSE {
                                unsafe { vaulty_dp_pause(dp.0, 1) };
                            } else if ftype == FT_RESUME {
                                unsafe { vaulty_dp_pause(dp.0, 0) };
                            } else if ftype == FT_COMPLETE_ACK {
                                break;
                            }
                        }
                    }
                }
                _ = poll.tick() => {
                    let mut st = DpStats::default();
                    unsafe { vaulty_dp_status(dp.0, &mut st) };
                    last_bytes = st.bytes_done;
                    last_wire = st.wire_bytes;
                    last_retries = st.retries;
                    last_hedges = st.hedges;
                    let secs = stream_sw.elapsed().as_secs_f64().max(0.05);
                    let bps = (st.bytes_done as f64) / secs;
                    if bps > peak_bps { peak_bps = bps; }
                    if st.state == STATE_COMPLETED {
                        // Wait briefly for receiver's final completeAck verification frame.
                        let wait_ack = if delta_used { 90 } else { 15 };
                        if let Ok(Ok((aft, anonce, apay))) = tokio::time::timeout(
                            Duration::from_secs(wait_ack),
                            read_frame(&mut stream),
                        ).await {
                            if let Ok(plain) = crypto.open(&apay, &anonce, aft) {
                                if aft == FT_COMPLETE_ACK && plain.len() >= 5 && plain[4] != 0 {
                                    final_state = "failed";
                                    final_err = Some("Receiver integrity verification failed.".into());
                                }
                            }
                        }
                        break;
                    }
                    if st.state == STATE_CANCELLED {
                        final_state = "cancelled";
                        final_err = Some(format_cancel_msg(true, Some(&sender_name), None));
                        break;
                    }
                    if st.state == STATE_FAILED {
                        final_state = "failed";
                        final_err = Some(format!("Data plane failed (code {}).", st.error_code));
                        break;
                    }
                    emit(TransferSnapshot {
                        state: if st.state == STATE_PAUSED { "paused" } else { "transferring" }.into(),
                        file_name: Some(file_name.clone()),
                        total_bytes: dp_file_size,
                        transferred_bytes: st.bytes_done,
                        completed_chunks: st.chunks_done as usize,
                        total_chunks: dp_total_chunks,
                        aggregate_speed_bps: bps,
                        peak_speed_bps: peak_bps,
                        wire_bytes: st.wire_bytes,
                        hedged_chunks: st.hedges,
                        retried_chunks: st.retries,
                        pairing_pin: Some(crypto.pairing_pin.clone()),
                        stage_index: 3,
                        stage_title: Some("Streaming chunks…".into()),
                        stage_detail: Some(format!(
                            "{} · {} · {} streams · {}",
                            active_mediums.join(" + "),
                            if config.turbo_wire_speed { "Turbo raw" } else { "AES-256-GCM" },
                            stream_count,
                            caps.crypto_accel_label
                        )),
                        mediums: active_mediums.clone(),
                        delta_reused_pct: reused_pct,
                        engine_mode: Some(if config.turbo_wire_speed { "Turbo" } else { "AES-256-GCM" }.into()),
                        ..Default::default()
                    });
                }
            }
        }

        drop(dp);
        *ctrl.dp.lock().unwrap() = None;
        for p in forwarded_ports { remove_adb_forward(p); }
        if let Some(p) = temp_sig { let _ = fs::remove_file(p); }
        if let Some(p) = temp_patch { let _ = fs::remove_file(p); }

        let elapsed_ms = started.elapsed().as_millis() as u64;
        let snap = TransferSnapshot {
            state: final_state.into(),
            file_name: Some(file_name.clone()),
            total_bytes: file_size,
            transferred_bytes: if final_state == "completed" { file_size } else { last_bytes },
            completed_chunks: if final_state == "completed" { total_chunks } else { 0 },
            total_chunks,
            aggregate_speed_bps: if elapsed_ms > 0 { (file_size as f64) / (elapsed_ms as f64 / 1000.0) } else { 0.0 },
            peak_speed_bps: peak_bps,
            wire_bytes: last_wire,
            hedged_chunks: last_hedges,
            retried_chunks: last_retries,
            pairing_pin: Some(crypto.pairing_pin),
            error: final_err,
            stage_index: if final_state == "completed" { 5 } else { 3 },
            stage_title: Some(if final_state == "completed" { "Verified & delivered" } else { "Ended" }.into()),
            cancelled_by: remote_cancelled_by,
            elapsed_ms,
            mediums: active_mediums.clone(),
            delta_reused_pct: reused_pct,
            engine_mode: Some(if config.turbo_wire_speed { "Turbo" } else { "AES-256-GCM" }.into()),
            ..Default::default()
        };
        emit(snap.clone());
        on_event(TransferEvent::History(TransferHistoryEntry {
            file_name,
            size_bytes: file_size,
            direction: "sent".into(),
            status: final_state.into(),
            duration_ms: elapsed_ms,
            peak_bps,
            mediums: active_mediums,
            at: now_iso(),
        }));
        *self.active.lock().unwrap() = None;
        Ok(snap)
    }
}

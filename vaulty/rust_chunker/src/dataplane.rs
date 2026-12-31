//! Native multi-threaded, zero-copy TCP + file data plane for Vaulty Direct Share.
//!
//! Keeps 100% of Vaulty's Flutter/Dart UI, discovery, QR pairing, and approval UX
//! unchanged while moving the hot data path completely out of Dart:
//! `read_at` → `fast_chunk_hash_64` → entropy probe → in-place LZ4 → hardware
//! `AES-256-GCM` → tuned OS `TcpStream` (`SO_SNDBUF`/`SO_RCVBUF`, `TCP_NODELAY`)
//! → lock-free parallel `write_at` reconstruction.

use aes_gcm::aead::{AeadInPlace, KeyInit};
use aes_gcm::{Aes256Gcm, Nonce, Tag};
use direct_share_core::compression::{is_likely_compressible, lz4_compress_block_into, lz4_decompress_block_into};
use direct_share_core::fast_chunk_hash_64;
use sha2::{Digest, Sha256};
use std::collections::{HashMap, VecDeque};
use std::ffi::{CStr, c_void};
use std::fs::{File, OpenOptions};
use std::io::{ErrorKind, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream, ToSocketAddrs};
use std::os::raw::c_char;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicU8, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

const DP_MAGIC: &[u8; 4] = b"VDP1";
const FRAME_MAGIC0: u8 = 0x56; // 'V'
const FRAME_MAGIC1: u8 = 0x54; // 'T'
const FRAME_VERSION: u8 = 0x01;
const FRAME_HDR_LEN: usize = 20;
const CHUNK_HDR_LEN: usize = 28;
const MAX_WIRE_PAYLOAD: usize = 16 * 1024 * 1024 + 128 * 1024;
const MAX_ORIG_CHUNK: usize = 16 * 1024 * 1024;

const FT_CHUNK: u8 = 0x04;
const FT_ACK: u8 = 0x05;
const FT_NACK: u8 = 0x06;
const FT_DONE: u8 = 0x0B;
const FT_COMPRESSED_CHUNK: u8 = 0x11;

pub const STATE_RUNNING: u64 = 0;
pub const STATE_PAUSED: u64 = 1;
pub const STATE_COMPLETED: u64 = 2;
pub const STATE_CANCELLED: u64 = 3;
pub const STATE_FAILED: u64 = 4;

const FLAG_RAW: u32 = 0;
const FLAG_LZ4: u32 = 1;

#[repr(C)]
#[derive(Default, Clone, Copy)]
pub struct DpStats {
    pub state: u64,
    pub bytes_done: u64,
    pub chunks_done: u64,
    pub wire_bytes: u64,
    pub compressed_chunks: u64,
    pub raw_chunks: u64,
    pub retries: u64,
    pub error_code: u64,
}

struct SharedState {
    state: AtomicU64,
    paused: AtomicBool,
    cancelled: AtomicBool,
    bytes_done: AtomicU64,
    chunks_done: AtomicU64,
    wire_bytes: AtomicU64,
    compressed_chunks: AtomicU64,
    raw_chunks: AtomicU64,
    retries: AtomicU64,
    error_code: AtomicU64,
    bitmask: Vec<AtomicU8>,
}

impl SharedState {
    fn new(total_chunks: usize, initial_bitmask: &[u8]) -> Self {
        let mut bitmask = Vec::with_capacity(total_chunks);
        for i in 0..total_chunks {
            let set = initial_bitmask
                .get(i >> 3)
                .map(|b| (b >> (i & 7)) & 1)
                .unwrap_or(0);
            bitmask.push(AtomicU8::new(set));
        }
        Self {
            state: AtomicU64::new(STATE_RUNNING),
            paused: AtomicBool::new(false),
            cancelled: AtomicBool::new(false),
            bytes_done: AtomicU64::new(0),
            chunks_done: AtomicU64::new(0),
            wire_bytes: AtomicU64::new(0),
            compressed_chunks: AtomicU64::new(0),
            raw_chunks: AtomicU64::new(0),
            retries: AtomicU64::new(0),
            error_code: AtomicU64::new(0),
            bitmask,
        }
    }

    fn snapshot(&self) -> DpStats {
        let mut st = self.state.load(Ordering::Acquire);
        if st == STATE_RUNNING && self.paused.load(Ordering::Acquire) {
            st = STATE_PAUSED;
        }
        DpStats {
            state: st,
            bytes_done: self.bytes_done.load(Ordering::Relaxed),
            chunks_done: self.chunks_done.load(Ordering::Relaxed),
            wire_bytes: self.wire_bytes.load(Ordering::Relaxed),
            compressed_chunks: self.compressed_chunks.load(Ordering::Relaxed),
            raw_chunks: self.raw_chunks.load(Ordering::Relaxed),
            retries: self.retries.load(Ordering::Relaxed),
            error_code: self.error_code.load(Ordering::Relaxed),
        }
    }
}

pub struct DpHandle {
    shared: Arc<SharedState>,
    wake: Arc<Condvar>,
    wake_mu: Arc<Mutex<()>>,
    threads: Option<Vec<JoinHandle<()>>>,
}

impl DpHandle {
    fn stop_and_join(&mut self) {
        self.shared.cancelled.store(true, Ordering::Release);
        self.shared.paused.store(false, Ordering::Release);
        {
            let _g = self.wake_mu.lock().unwrap_or_else(|e| e.into_inner());
            self.wake.notify_all();
        }
        if let Some(handles) = self.threads.take() {
            for h in handles {
                let _ = h.join();
            }
        }
    }
}

impl Drop for DpHandle {
    fn drop(&mut self) {
        self.stop_and_join();
    }
}

fn derive_auth_token(session_key: &[u8; 32]) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(session_key);
    hasher.update(b"vaulty-dp-v1");
    hasher.finalize().into()
}

#[inline]
fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for i in 0..a.len() {
        diff |= a[i] ^ b[i];
    }
    diff == 0
}

#[inline]
fn build_nonce(stream_id: u16, counter: u64, is_sender: bool) -> [u8; 12] {
    let mut out = [0u8; 12];
    out[0..2].copy_from_slice(&stream_id.to_be_bytes());
    out[2..4].copy_from_slice(&(((counter >> 32) & 0xFFFF) as u16).to_be_bytes());
    out[4..8].copy_from_slice(&((counter & 0xFFFF_FFFF) as u32).to_be_bytes());
    out[8] = if is_sender { 1 } else { 0 };
    out
}

#[inline]
fn encode_frame_header(out: &mut [u8; FRAME_HDR_LEN], frame_type: u8, payload_len: usize, nonce: &[u8; 12]) {
    out[0] = FRAME_MAGIC0;
    out[1] = FRAME_MAGIC1;
    out[2] = FRAME_VERSION;
    out[3] = frame_type;
    out[4..8].copy_from_slice(&(payload_len as u32).to_be_bytes());
    out[8..20].copy_from_slice(nonce);
}

#[inline]
fn encode_chunk_header(
    out: &mut [u8; CHUNK_HDR_LEN],
    chunk_idx: u32,
    offset: u64,
    hash64: u64,
    orig_len: u32,
    flags: u32,
) {
    out[0..4].copy_from_slice(&chunk_idx.to_be_bytes());
    out[4..12].copy_from_slice(&offset.to_be_bytes());
    out[12..20].copy_from_slice(&hash64.to_be_bytes());
    out[20..24].copy_from_slice(&orig_len.to_be_bytes());
    out[24..28].copy_from_slice(&flags.to_be_bytes());
}

#[inline]
fn decode_chunk_header(buf: &[u8]) -> Option<(u32, u64, u64, u32, u32)> {
    if buf.len() < CHUNK_HDR_LEN {
        return None;
    }
    let idx = u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]);
    let off = u64::from_be_bytes([
        buf[4], buf[5], buf[6], buf[7], buf[8], buf[9], buf[10], buf[11],
    ]);
    let hash = u64::from_be_bytes([
        buf[12], buf[13], buf[14], buf[15], buf[16], buf[17], buf[18], buf[19],
    ]);
    let orig_len = u32::from_be_bytes([buf[20], buf[21], buf[22], buf[23]]);
    let flags = u32::from_be_bytes([buf[24], buf[25], buf[26], buf[27]]);
    Some((idx, off, hash, orig_len, flags))
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn tune_tcp_stream(stream: &TcpStream, buf_bytes: i32) {
    use std::os::unix::io::AsRawFd;
    extern "C" {
        fn setsockopt(
            fd: i32,
            level: i32,
            optname: i32,
            optval: *const c_void,
            optlen: u32,
        ) -> i32;
    }
    const SOL_SOCKET: i32 = 1;
    const SO_SNDBUF: i32 = 7;
    const SO_RCVBUF: i32 = 8;

    let _ = stream.set_nodelay(true);
    if buf_bytes > 0 {
        let fd = stream.as_raw_fd();
        let val = buf_bytes;
        unsafe {
            setsockopt(
                fd,
                SOL_SOCKET,
                SO_SNDBUF,
                &val as *const i32 as *const c_void,
                std::mem::size_of::<i32>() as u32,
            );
            setsockopt(
                fd,
                SOL_SOCKET,
                SO_RCVBUF,
                &val as *const i32 as *const c_void,
                std::mem::size_of::<i32>() as u32,
            );
        }
    }
}

#[cfg(target_os = "windows")]
fn tune_tcp_stream(stream: &TcpStream, buf_bytes: i32) {
    use std::os::windows::io::AsRawSocket;
    #[link(name = "ws2_32")]
    extern "system" {
        fn setsockopt(
            s: usize,
            level: i32,
            optname: i32,
            optval: *const c_char,
            optlen: i32,
        ) -> i32;
    }
    const SOL_SOCKET: i32 = 0xFFFF;
    const SO_SNDBUF: i32 = 0x1001;
    const SO_RCVBUF: i32 = 0x1002;

    let _ = stream.set_nodelay(true);
    if buf_bytes > 0 {
        let sock = stream.as_raw_socket() as usize;
        let val = buf_bytes;
        unsafe {
            setsockopt(
                sock,
                SOL_SOCKET,
                SO_SNDBUF,
                &val as *const i32 as *const c_char,
                std::mem::size_of::<i32>() as i32,
            );
            setsockopt(
                sock,
                SOL_SOCKET,
                SO_RCVBUF,
                &val as *const i32 as *const c_char,
                std::mem::size_of::<i32>() as i32,
            );
        }
    }
}

#[cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))]
fn tune_tcp_stream(stream: &TcpStream, _buf_bytes: i32) {
    let _ = stream.set_nodelay(true);
}

#[cfg(unix)]
fn read_exact_at(file: &File, mut buf: &mut [u8], mut offset: u64) -> std::io::Result<()> {
    use std::os::unix::fs::FileExt;
    while !buf.is_empty() {
        match file.read_at(buf, offset) {
            Ok(0) => {
                return Err(std::io::Error::new(
                    ErrorKind::UnexpectedEof,
                    "short read",
                ));
            }
            Ok(n) => {
                offset += n as u64;
                let tmp = buf;
                buf = &mut tmp[n..];
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

#[cfg(unix)]
fn write_all_at(file: &File, mut buf: &[u8], mut offset: u64) -> std::io::Result<()> {
    use std::os::unix::fs::FileExt;
    while !buf.is_empty() {
        match file.write_at(buf, offset) {
            Ok(0) => {
                return Err(std::io::Error::new(
                    ErrorKind::WriteZero,
                    "failed to write chunk",
                ));
            }
            Ok(n) => {
                offset += n as u64;
                buf = &buf[n..];
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

#[cfg(windows)]
fn read_exact_at(file: &File, mut buf: &mut [u8], mut offset: u64) -> std::io::Result<()> {
    use std::os::windows::fs::FileExt;
    while !buf.is_empty() {
        let n = file.seek_read(buf, offset)?;
        if n == 0 {
            return Err(std::io::Error::new(
                ErrorKind::UnexpectedEof,
                "short read",
            ));
        }
        offset += n as u64;
        let tmp = buf;
        buf = &mut tmp[n..];
    }
    Ok(())
}

#[cfg(windows)]
fn write_all_at(file: &File, mut buf: &[u8], mut offset: u64) -> std::io::Result<()> {
    use std::os::windows::fs::FileExt;
    while !buf.is_empty() {
        let n = file.seek_write(buf, offset)?;
        if n == 0 {
            return Err(std::io::Error::new(
                ErrorKind::WriteZero,
                "failed to write chunk",
            ));
        }
        offset += n as u64;
        buf = &buf[n..];
    }
    Ok(())
}

/// Reads exactly `buf.len()` bytes while checking `shared.cancelled` on timeout.
fn read_exact_cancellable(
    stream: &mut TcpStream,
    buf: &mut [u8],
    shared: &SharedState,
) -> Result<bool, std::io::Error> {
    let mut off = 0usize;
    while off < buf.len() {
        if shared.cancelled.load(Ordering::Acquire) || shared.state.load(Ordering::Acquire) >= STATE_COMPLETED {
            return Ok(false);
        }
        match stream.read(&mut buf[off..]) {
            Ok(0) => {
                return Err(std::io::Error::new(ErrorKind::UnexpectedEof, "eof"));
            }
            Ok(n) => off += n,
            Err(e) if e.kind() == ErrorKind::WouldBlock || e.kind() == ErrorKind::TimedOut => {
                continue;
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    Ok(true)
}

fn send_ack_frame(
    stream: &mut TcpStream,
    cipher: Option<&Aes256Gcm>,
    stream_id: u16,
    ack_counter: &mut u64,
    frame_type: u8,
    chunk_idx: u32,
    status: u8,
) -> std::io::Result<()> {
    *ack_counter += 1;
    let nonce = build_nonce(stream_id, *ack_counter, false);
    let mut body = [0u8; 21]; // 5B plaintext + optional 16B tag
    body[0..4].copy_from_slice(&chunk_idx.to_be_bytes());
    body[4] = status;
    let payload_len = if let Some(c) = cipher {
        let tag = c
            .encrypt_in_place_detached(Nonce::from_slice(&nonce), &[frame_type], &mut body[..5])
            .map_err(|_| std::io::Error::new(ErrorKind::Other, "gcm seal"))?;
        body[5..21].copy_from_slice(tag.as_slice());
        21
    } else {
        5
    };
    let mut hdr = [0u8; FRAME_HDR_LEN];
    encode_frame_header(&mut hdr, frame_type, payload_len, &nonce);
    stream.write_all(&hdr)?;
    stream.write_all(&body[..payload_len])
}

struct SenderQueue {
    pending: VecDeque<usize>,
    in_flight: HashMap<usize, u16>,
    stream_inflight: HashMap<u16, usize>,
    acked: Vec<bool>,
    acked_count: usize,
    active_streams: usize,
}

/// Returns capability bitmask:
/// - bit 0 (1): native multi-threaded TCP/file data plane available
/// - bit 1 (2): hardware AES acceleration detected (`AES-NI` / ARMv8 `AES`+`PMULL`)
/// - bit 2 (4): hardware SHA-256 acceleration detected (`SHA-NI` / ARMv8 `SHA2`)
#[no_mangle]
pub extern "C" fn vaulty_dp_capabilities() -> u32 {
    let mut caps = 1u32;
    #[cfg(any(target_arch = "x86_64", target_arch = "x86"))]
    {
        if std::arch::is_x86_feature_detected!("aes")
            && std::arch::is_x86_feature_detected!("pclmulqdq")
        {
            caps |= 2;
        }
        if std::arch::is_x86_feature_detected!("sha") {
            caps |= 4;
        }
    }
    #[cfg(all(target_arch = "aarch64", any(target_os = "linux", target_os = "android")))]
    {
        extern "C" {
            fn getauxval(kind: usize) -> usize;
        }
        const AT_HWCAP: usize = 16;
        const HWCAP_AES: usize = 1 << 3;
        const HWCAP_PMULL: usize = 1 << 4;
        const HWCAP_SHA2: usize = 1 << 6;
        let hw = unsafe { getauxval(AT_HWCAP) };
        if (hw & HWCAP_AES) != 0 && (hw & HWCAP_PMULL) != 0 {
            caps |= 2;
        }
        if (hw & HWCAP_SHA2) != 0 {
            caps |= 4;
        }
    }
    caps
}

/// Starts a native Rust multi-stream receiver listening on an ephemeral port (`*out_port_ptr`).
#[no_mangle]
pub unsafe extern "C" fn vaulty_dp_recv_start(
    dest_path_ptr: *const c_char,
    file_size: u64,
    chunk_size: usize,
    total_chunks: usize,
    session_key_ptr: *const u8,
    encrypt_chunks: i32,
    initial_bitmask_ptr: *const u8,
    initial_bitmask_len: usize,
    max_streams: u32,
    socket_buf_bytes: i32,
    out_port_ptr: *mut u16,
) -> *mut DpHandle {
    if dest_path_ptr.is_null()
        || session_key_ptr.is_null()
        || out_port_ptr.is_null()
        || chunk_size == 0
        || chunk_size > MAX_ORIG_CHUNK
        || total_chunks == 0
        || (initial_bitmask_ptr.is_null() && initial_bitmask_len > 0)
    {
        return std::ptr::null_mut();
    }
    let Ok(dest_path) = CStr::from_ptr(dest_path_ptr).to_str() else {
        return std::ptr::null_mut();
    };
    let mut key = [0u8; 32];
    key.copy_from_slice(std::slice::from_raw_parts(session_key_ptr, 32));
    let auth_token = derive_auth_token(&key);
    let init_bm = if initial_bitmask_len == 0 {
        &[]
    } else {
        std::slice::from_raw_parts(initial_bitmask_ptr, initial_bitmask_len)
    };

    let Ok(file) = OpenOptions::new().create(true).write(true).open(dest_path) else {
        return std::ptr::null_mut();
    };
    if file.set_len(file_size).is_err() {
        return std::ptr::null_mut();
    }
    let file = Arc::new(file);

    let Ok(listener) = TcpListener::bind("0.0.0.0:0") else {
        return std::ptr::null_mut();
    };
    let Ok(local_addr) = listener.local_addr() else {
        return std::ptr::null_mut();
    };
    if listener.set_nonblocking(true).is_err() {
        return std::ptr::null_mut();
    }
    *out_port_ptr = local_addr.port();

    let shared = Arc::new(SharedState::new(total_chunks, init_bm));
    // Pre-populate already-verified chunks/bytes from resume checkpoint.
    let mut pre_chunks = 0u64;
    let mut pre_bytes = 0u64;
    for i in 0..total_chunks {
        if shared.bitmask[i].load(Ordering::Relaxed) == 1 {
            pre_chunks += 1;
            let start = (i as u64) * (chunk_size as u64);
            let len = file_size.saturating_sub(start).min(chunk_size as u64);
            pre_bytes += len;
        }
    }
    shared.chunks_done.store(pre_chunks, Ordering::Relaxed);
    shared.bytes_done.store(pre_bytes, Ordering::Relaxed);
    if pre_chunks == total_chunks as u64 {
        shared.state.store(STATE_COMPLETED, Ordering::Release);
    }

    let wake = Arc::new(Condvar::new());
    let wake_mu = Arc::new(Mutex::new(()));
    let encrypt = encrypt_chunks != 0;
    let max_accept = max_streams.clamp(1, 16) as usize;
    let shared_acc = Arc::clone(&shared);

    let accept_handle = thread::spawn(move || {
        let mut workers: Vec<JoinHandle<()>> = Vec::new();
        while !shared_acc.cancelled.load(Ordering::Acquire)
            && shared_acc.state.load(Ordering::Acquire) < STATE_COMPLETED
        {
            match listener.accept() {
                Ok((mut stream, _)) => {
                    if workers.len() >= max_accept {
                        let _ = stream.shutdown(std::net::Shutdown::Both);
                        continue;
                    }
                    let _ = stream.set_nonblocking(false);
                    tune_tcp_stream(&stream, socket_buf_bytes);
                    let _ = stream.set_read_timeout(Some(Duration::from_millis(400)));
                    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));

                    let shared_w = Arc::clone(&shared_acc);
                    let file_w = Arc::clone(&file);
                    workers.push(thread::spawn(move || {
                        let mut hs = [0u8; 38];
                        if !matches!(read_exact_cancellable(&mut stream, &mut hs, &shared_w), Ok(true)) {
                            return;
                        }
                        if &hs[0..4] != DP_MAGIC || !ct_eq(&hs[4..36], &auth_token) {
                            return;
                        }
                        let stream_id = u16::from_be_bytes([hs[36], hs[37]]);
                        if stream.write_all(&[0u8]).is_err() {
                            return;
                        }

                        let cipher = if encrypt {
                            Aes256Gcm::new_from_slice(&key).ok()
                        } else {
                            None
                        };
                        let mut hdr = [0u8; FRAME_HDR_LEN];
                        let mut wire_buf: Vec<u8> = Vec::with_capacity(chunk_size + 64);
                        let mut plain_buf: Vec<u8> = Vec::with_capacity(chunk_size);
                        let mut ack_counter = 0u64;

                        loop {
                            if shared_w.cancelled.load(Ordering::Acquire)
                                || shared_w.state.load(Ordering::Acquire) >= STATE_COMPLETED
                            {
                                break;
                            }
                            match read_exact_cancellable(&mut stream, &mut hdr, &shared_w) {
                                Ok(true) => {}
                                Ok(false) => break,
                                Err(_) => break,
                            }
                            if hdr[0] != FRAME_MAGIC0
                                || hdr[1] != FRAME_MAGIC1
                                || hdr[2] != FRAME_VERSION
                            {
                                break;
                            }
                            let frame_type = hdr[3];
                            let payload_len =
                                u32::from_be_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]) as usize;
                            if payload_len > MAX_WIRE_PAYLOAD {
                                break;
                            }
                            let mut nonce = [0u8; 12];
                            nonce.copy_from_slice(&hdr[8..20]);

                            if wire_buf.len() < payload_len {
                                wire_buf.resize(payload_len, 0);
                            }
                            if payload_len > 0 {
                                match read_exact_cancellable(
                                    &mut stream,
                                    &mut wire_buf[..payload_len],
                                    &shared_w,
                                ) {
                                    Ok(true) => {}
                                    _ => break,
                                }
                            }
                            shared_w
                                .wire_bytes
                                .fetch_add((FRAME_HDR_LEN + payload_len) as u64, Ordering::Relaxed);

                            if frame_type == FT_DONE {
                                if shared_w.chunks_done.load(Ordering::Acquire)
                                    >= total_chunks as u64
                                {
                                    let _ = file_w.sync_data();
                                    shared_w.state.store(STATE_COMPLETED, Ordering::Release);
                                }
                                break;
                            }
                            if frame_type != FT_CHUNK && frame_type != FT_COMPRESSED_CHUNK {
                                continue;
                            }

                            let pt_len = if let Some(ref c) = cipher {
                                if payload_len < 16 {
                                    break;
                                }
                                let ct_len = payload_len - 16;
                                let (ct_slice, tag_slice) = wire_buf[..payload_len].split_at_mut(ct_len);
                                let tag = Tag::from_slice(tag_slice);
                                let res = c.decrypt_in_place_detached(
                                    Nonce::from_slice(&nonce),
                                    &[frame_type],
                                    ct_slice,
                                    tag,
                                );
                                if res.is_err() {
                                    break;
                                }
                                ct_len
                            } else {
                                payload_len
                            };

                            let Some((idx, offset, expected_hash, orig_len_u32, flags)) =
                                decode_chunk_header(&wire_buf[..pt_len])
                            else {
                                break;
                            };
                            let idx_u = idx as usize;
                            let orig_len = orig_len_u32 as usize;
                            if idx_u >= total_chunks
                                || orig_len > MAX_ORIG_CHUNK
                                || offset.saturating_add(orig_len as u64) > file_size
                            {
                                let _ = send_ack_frame(
                                    &mut stream,
                                    cipher.as_ref(),
                                    stream_id,
                                    &mut ack_counter,
                                    FT_NACK,
                                    idx,
                                    1,
                                );
                                continue;
                            }

                            if shared_w.bitmask[idx_u].load(Ordering::Acquire) == 1 {
                                let _ = send_ack_frame(
                                    &mut stream,
                                    cipher.as_ref(),
                                    stream_id,
                                    &mut ack_counter,
                                    FT_ACK,
                                    idx,
                                    0,
                                );
                                continue;
                            }

                            let body = &wire_buf[CHUNK_HDR_LEN..pt_len];
                            let data_slice: &[u8] = if flags == FLAG_LZ4 {
                                if plain_buf.len() < orig_len {
                                    plain_buf.resize(orig_len, 0);
                                }
                                if lz4_decompress_block_into(body, &mut plain_buf[..orig_len], orig_len)
                                    .is_err()
                                {
                                    let _ = send_ack_frame(
                                        &mut stream,
                                        cipher.as_ref(),
                                        stream_id,
                                        &mut ack_counter,
                                        FT_NACK,
                                        idx,
                                        1,
                                    );
                                    continue;
                                }
                                shared_w.compressed_chunks.fetch_add(1, Ordering::Relaxed);
                                &plain_buf[..orig_len]
                            } else {
                                if body.len() != orig_len {
                                    let _ = send_ack_frame(
                                        &mut stream,
                                        cipher.as_ref(),
                                        stream_id,
                                        &mut ack_counter,
                                        FT_NACK,
                                        idx,
                                        1,
                                    );
                                    continue;
                                }
                                shared_w.raw_chunks.fetch_add(1, Ordering::Relaxed);
                                body
                            };

                            if fast_chunk_hash_64(data_slice) != expected_hash {
                                let _ = send_ack_frame(
                                    &mut stream,
                                    cipher.as_ref(),
                                    stream_id,
                                    &mut ack_counter,
                                    FT_NACK,
                                    idx,
                                    1,
                                );
                                continue;
                            }

                            if write_all_at(&file_w, data_slice, offset).is_err() {
                                shared_w.error_code.store(30, Ordering::Release);
                                shared_w.state.store(STATE_FAILED, Ordering::Release);
                                break;
                            }

                            if shared_w.bitmask[idx_u]
                                .compare_exchange(0, 1, Ordering::SeqCst, Ordering::SeqCst)
                                .is_ok()
                            {
                                shared_w
                                    .bytes_done
                                    .fetch_add(orig_len as u64, Ordering::Relaxed);
                                let done =
                                    shared_w.chunks_done.fetch_add(1, Ordering::AcqRel) + 1;
                                if done >= total_chunks as u64 {
                                    let _ = file_w.sync_data();
                                    shared_w.state.store(STATE_COMPLETED, Ordering::Release);
                                }
                            }

                            if send_ack_frame(
                                &mut stream,
                                cipher.as_ref(),
                                stream_id,
                                &mut ack_counter,
                                FT_ACK,
                                idx,
                                0,
                            )
                            .is_err()
                            {
                                break;
                            }
                        }
                    }));
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(12));
                }
                Err(_) => break,
            }
        }
        if shared_acc.cancelled.load(Ordering::Acquire)
            && shared_acc.state.load(Ordering::Acquire) < STATE_COMPLETED
        {
            shared_acc.state.store(STATE_CANCELLED, Ordering::Release);
        }
        for w in workers {
            let _ = w.join();
        }
    });

    Box::into_raw(Box::new(DpHandle {
        shared,
        wake,
        wake_mu,
        threads: Some(vec![accept_handle]),
    }))
}

/// Starts a native Rust multi-stream sender connecting `stream_count` TCP pipes to `host:port`.
#[no_mangle]
pub unsafe extern "C" fn vaulty_dp_send_start(
    src_path_ptr: *const c_char,
    host_ptr: *const c_char,
    port: u16,
    file_size: u64,
    chunk_size: usize,
    total_chunks: usize,
    session_key_ptr: *const u8,
    encrypt_chunks: i32,
    auto_compress: i32,
    initial_bitmask_ptr: *const u8,
    initial_bitmask_len: usize,
    stream_count: u32,
    per_stream_inflight: u32,
    socket_buf_bytes: i32,
) -> *mut DpHandle {
    if src_path_ptr.is_null()
        || host_ptr.is_null()
        || session_key_ptr.is_null()
        || chunk_size == 0
        || chunk_size > MAX_ORIG_CHUNK
        || total_chunks == 0
        || port == 0
        || (initial_bitmask_ptr.is_null() && initial_bitmask_len > 0)
    {
        return std::ptr::null_mut();
    }
    let (Ok(src_path), Ok(host)) = (
        CStr::from_ptr(src_path_ptr).to_str(),
        CStr::from_ptr(host_ptr).to_str(),
    ) else {
        return std::ptr::null_mut();
    };
    let mut key = [0u8; 32];
    key.copy_from_slice(std::slice::from_raw_parts(session_key_ptr, 32));
    let auth_token = derive_auth_token(&key);
    let init_bm = if initial_bitmask_len == 0 {
        &[]
    } else {
        std::slice::from_raw_parts(initial_bitmask_ptr, initial_bitmask_len)
    };

    let Ok(file) = File::open(src_path) else {
        return std::ptr::null_mut();
    };
    let file = Arc::new(file);

    let addrs: Vec<SocketAddr> = match (host, port).to_socket_addrs() {
        Ok(it) => it.collect(),
        Err(_) => return std::ptr::null_mut(),
    };
    let Some(target_addr) = addrs.first().copied() else {
        return std::ptr::null_mut();
    };

    let shared = Arc::new(SharedState::new(total_chunks, init_bm));
    let wake = Arc::new(Condvar::new());
    let wake_mu = Arc::new(Mutex::new(()));

    let mut pending = VecDeque::with_capacity(total_chunks);
    let mut acked = vec![false; total_chunks];
    let mut acked_count = 0usize;
    let mut pre_bytes = 0u64;
    for i in 0..total_chunks {
        if shared.bitmask[i].load(Ordering::Relaxed) == 1 {
            acked[i] = true;
            acked_count += 1;
            let start = (i as u64) * (chunk_size as u64);
            pre_bytes += file_size.saturating_sub(start).min(chunk_size as u64);
        } else {
            pending.push_back(i);
        }
    }
    shared.chunks_done.store(acked_count as u64, Ordering::Relaxed);
    shared.bytes_done.store(pre_bytes, Ordering::Relaxed);
    if acked_count == total_chunks {
        shared.state.store(STATE_COMPLETED, Ordering::Release);
        return Box::into_raw(Box::new(DpHandle {
            shared,
            wake,
            wake_mu,
            threads: Some(Vec::new()),
        }));
    }

    let wanted = stream_count.clamp(1, 8) as usize;
    let inflight_cap = per_stream_inflight.clamp(1, 16) as usize;
    let mut connected: Vec<(u16, TcpStream)> = Vec::with_capacity(wanted);
    for i in 0..wanted {
        let stream_id = (i + 1) as u16;
        let Ok(mut stream) =
            TcpStream::connect_timeout(&target_addr, Duration::from_millis(1200))
        else {
            continue;
        };
        tune_tcp_stream(&stream, socket_buf_bytes);
        let _ = stream.set_read_timeout(Some(Duration::from_millis(250)));
        let _ = stream.set_write_timeout(Some(Duration::from_secs(15)));

        let mut hs = [0u8; 38];
        hs[0..4].copy_from_slice(DP_MAGIC);
        hs[4..36].copy_from_slice(&auth_token);
        hs[36..38].copy_from_slice(&stream_id.to_be_bytes());
        if stream.write_all(&hs).is_err() {
            continue;
        }
        let mut resp = [0u8; 1];
        if stream.read_exact(&mut resp).is_err() || resp[0] != 0 {
            continue;
        }
        connected.push((stream_id, stream));
    }

    if connected.is_empty() {
        shared.error_code.store(10, Ordering::Release);
        shared.state.store(STATE_FAILED, Ordering::Release);
        return Box::into_raw(Box::new(DpHandle {
            shared,
            wake,
            wake_mu,
            threads: Some(Vec::new()),
        }));
    }

    let queue = Arc::new((
        Mutex::new(SenderQueue {
            pending,
            in_flight: HashMap::new(),
            stream_inflight: HashMap::new(),
            acked,
            acked_count,
            active_streams: connected.len(),
        }),
        Condvar::new(),
    ));
    let encrypt = encrypt_chunks != 0;
    let try_comp = auto_compress != 0;
    let mut threads = Vec::with_capacity(connected.len() * 2);

    for (stream_id, mut write_stream) in connected {
        let Ok(mut read_stream) = write_stream.try_clone() else {
            continue;
        };

        let shared_r = Arc::clone(&shared);
        let queue_r = Arc::clone(&queue);
        threads.push(thread::spawn(move || {
            let cipher = if encrypt {
                Aes256Gcm::new_from_slice(&key).ok()
            } else {
                None
            };
            let mut hdr = [0u8; FRAME_HDR_LEN];
            let mut body = [0u8; 21];
            loop {
                if shared_r.cancelled.load(Ordering::Acquire)
                    || shared_r.state.load(Ordering::Acquire) >= STATE_COMPLETED
                {
                    break;
                }
                match read_exact_cancellable(&mut read_stream, &mut hdr, &shared_r) {
                    Ok(true) => {}
                    _ => break,
                }
                if hdr[0] != FRAME_MAGIC0 || hdr[1] != FRAME_MAGIC1 || hdr[2] != FRAME_VERSION {
                    break;
                }
                let frame_type = hdr[3];
                let payload_len = u32::from_be_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]) as usize;
                if payload_len > body.len() {
                    break;
                }
                let mut nonce = [0u8; 12];
                nonce.copy_from_slice(&hdr[8..20]);
                if !matches!(
                    read_exact_cancellable(&mut read_stream, &mut body[..payload_len], &shared_r),
                    Ok(true)
                ) {
                    break;
                }
                let pt_len = if let Some(ref c) = cipher {
                    if payload_len < 16 {
                        break;
                    }
                    let ct_len = payload_len - 16;
                    let (ct_slice, tag_slice) = body[..payload_len].split_at_mut(ct_len);
                    let tag = Tag::from_slice(tag_slice);
                    if c.decrypt_in_place_detached(
                        Nonce::from_slice(&nonce),
                        &[frame_type],
                        ct_slice,
                        tag,
                    )
                    .is_err()
                    {
                        break;
                    }
                    ct_len
                } else {
                    payload_len
                };
                if pt_len < 5 {
                    continue;
                }
                let idx = u32::from_be_bytes([body[0], body[1], body[2], body[3]]) as usize;
                let status = body[4];
                if idx >= total_chunks {
                    continue;
                }

                let (mu, cv) = &*queue_r;
                let mut q = mu.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(owner) = q.in_flight.remove(&idx) {
                    if let Some(cnt) = q.stream_inflight.get_mut(&owner) {
                        *cnt = cnt.saturating_sub(1);
                    }
                }
                if frame_type == FT_ACK && status == 0 {
                    if !q.acked[idx] {
                        q.acked[idx] = true;
                        q.acked_count += 1;
                        shared_r.bitmask[idx].store(1, Ordering::Release);
                        let start = (idx as u64) * (chunk_size as u64);
                        let len = file_size.saturating_sub(start).min(chunk_size as u64);
                        shared_r.bytes_done.fetch_add(len, Ordering::Relaxed);
                        shared_r.chunks_done.store(q.acked_count as u64, Ordering::Release);
                        if q.acked_count >= total_chunks {
                            shared_r.state.store(STATE_COMPLETED, Ordering::Release);
                        }
                    }
                } else if !q.acked[idx] && !q.in_flight.contains_key(&idx) {
                    q.pending.push_front(idx);
                    shared_r.retries.fetch_add(1, Ordering::Relaxed);
                }
                cv.notify_all();
            }

            // On stream exit, re-queue any chunks still owned by this stream.
            let (mu, cv) = &*queue_r;
            let mut q = mu.lock().unwrap_or_else(|e| e.into_inner());
            let mut requeued = Vec::new();
            let sq = &mut *q;
            let acked_ref = &sq.acked;
            sq.in_flight.retain(|&idx, &mut owner| {
                if owner == stream_id {
                    if !acked_ref[idx] {
                        requeued.push(idx);
                    }
                    false
                } else {
                    true
                }
            });
            for idx in requeued {
                q.pending.push_front(idx);
                shared_r.retries.fetch_add(1, Ordering::Relaxed);
            }
            q.stream_inflight.insert(stream_id, 0);
            q.active_streams = q.active_streams.saturating_sub(1);
            if q.active_streams == 0
                && q.acked_count < total_chunks
                && !shared_r.cancelled.load(Ordering::Acquire)
                && shared_r.state.load(Ordering::Acquire) < STATE_COMPLETED
            {
                shared_r.error_code.store(20, Ordering::Release);
                shared_r.state.store(STATE_FAILED, Ordering::Release);
            }
            cv.notify_all();
        }));

        let shared_w = Arc::clone(&shared);
        let queue_w = Arc::clone(&queue);
        let file_w = Arc::clone(&file);
        threads.push(thread::spawn(move || {
            let cipher = if encrypt {
                Aes256Gcm::new_from_slice(&key).ok()
            } else {
                None
            };
            let mut read_buf = vec![0u8; chunk_size];
            let mut lz4_buf = if try_comp {
                vec![0u8; chunk_size]
            } else {
                Vec::new()
            };
            let mut enc_buf = if encrypt {
                vec![0u8; CHUNK_HDR_LEN + chunk_size + 16]
            } else {
                Vec::new()
            };
            let mut counter = 0u64;

            loop {
                let next_idx = {
                    let (mu, cv) = &*queue_w;
                    let mut q = mu.lock().unwrap_or_else(|e| e.into_inner());
                    loop {
                        if shared_w.cancelled.load(Ordering::Acquire) {
                            shared_w.state.store(STATE_CANCELLED, Ordering::Release);
                            break None;
                        }
                        if shared_w.state.load(Ordering::Acquire) >= STATE_COMPLETED {
                            break None;
                        }
                        let my_inflight = *q.stream_inflight.get(&stream_id).unwrap_or(&0);
                        if !shared_w.paused.load(Ordering::Acquire) && my_inflight < inflight_cap {
                            if let Some(idx) = q.pending.pop_front() {
                                if q.acked[idx] {
                                    continue;
                                }
                                q.in_flight.insert(idx, stream_id);
                                *q.stream_inflight.entry(stream_id).or_insert(0) += 1;
                                break Some(idx);
                            }
                        }
                        if q.acked_count >= total_chunks {
                            shared_w.state.store(STATE_COMPLETED, Ordering::Release);
                            break None;
                        }
                        let (g, _) = cv
                            .wait_timeout(q, Duration::from_millis(50))
                            .unwrap_or_else(|e| e.into_inner());
                        q = g;
                    }
                };

                let Some(idx) = next_idx else {
                    if shared_w.state.load(Ordering::Acquire) == STATE_COMPLETED {
                        counter += 1;
                        let nonce = build_nonce(stream_id, counter, true);
                        let mut done_hdr = [0u8; FRAME_HDR_LEN];
                        encode_frame_header(&mut done_hdr, FT_DONE, 0, &nonce);
                        let _ = write_stream.write_all(&done_hdr);
                    }
                    break;
                };

                let offset = (idx as u64) * (chunk_size as u64);
                let orig_len = file_size.saturating_sub(offset).min(chunk_size as u64) as usize;
                if read_exact_at(&file_w, &mut read_buf[..orig_len], offset).is_err() {
                    shared_w.error_code.store(25, Ordering::Release);
                    shared_w.state.store(STATE_FAILED, Ordering::Release);
                    break;
                }
                let raw_slice = &read_buf[..orig_len];
                let hash64 = fast_chunk_hash_64(raw_slice);

                let (frame_type, flags, body_slice): (u8, u32, &[u8]) = if try_comp
                    && orig_len >= 4096
                    && is_likely_compressible(raw_slice)
                {
                    let budget = orig_len.saturating_mul(94) / 100;
                    if let Some(n) = lz4_compress_block_into(raw_slice, &mut lz4_buf[..budget]) {
                        shared_w.compressed_chunks.fetch_add(1, Ordering::Relaxed);
                        (FT_COMPRESSED_CHUNK, FLAG_LZ4, &lz4_buf[..n])
                    } else {
                        shared_w.raw_chunks.fetch_add(1, Ordering::Relaxed);
                        (FT_CHUNK, FLAG_RAW, raw_slice)
                    }
                } else {
                    shared_w.raw_chunks.fetch_add(1, Ordering::Relaxed);
                    (FT_CHUNK, FLAG_RAW, raw_slice)
                };

                counter += 1;
                let nonce = build_nonce(stream_id, counter, true);
                let mut chdr = [0u8; CHUNK_HDR_LEN];
                encode_chunk_header(&mut chdr, idx as u32, offset, hash64, orig_len as u32, flags);

                let send_res = if let Some(ref c) = cipher {
                    let pt_len = CHUNK_HDR_LEN + body_slice.len();
                    let total_wire = pt_len + 16;
                    enc_buf[..CHUNK_HDR_LEN].copy_from_slice(&chdr);
                    enc_buf[CHUNK_HDR_LEN..pt_len].copy_from_slice(body_slice);
                    match c.encrypt_in_place_detached(
                        Nonce::from_slice(&nonce),
                        &[frame_type],
                        &mut enc_buf[..pt_len],
                    ) {
                        Ok(tag) => {
                            enc_buf[pt_len..total_wire].copy_from_slice(tag.as_slice());
                            let mut fhdr = [0u8; FRAME_HDR_LEN];
                            encode_frame_header(&mut fhdr, frame_type, total_wire, &nonce);
                            shared_w
                                .wire_bytes
                                .fetch_add((FRAME_HDR_LEN + total_wire) as u64, Ordering::Relaxed);
                            write_stream
                                .write_all(&fhdr)
                                .and_then(|_| write_stream.write_all(&enc_buf[..total_wire]))
                        }
                        Err(_) => Err(std::io::Error::new(ErrorKind::Other, "gcm seal")),
                    }
                } else {
                    let pt_len = CHUNK_HDR_LEN + body_slice.len();
                    let mut combined_hdr = [0u8; FRAME_HDR_LEN + CHUNK_HDR_LEN];
                    let (fh, ch) = combined_hdr.split_at_mut(FRAME_HDR_LEN);
                    encode_frame_header(fh.try_into().unwrap(), frame_type, pt_len, &nonce);
                    ch.copy_from_slice(&chdr);
                    shared_w
                        .wire_bytes
                        .fetch_add((FRAME_HDR_LEN + pt_len) as u64, Ordering::Relaxed);
                    write_stream
                        .write_all(&combined_hdr)
                        .and_then(|_| write_stream.write_all(body_slice))
                };

                if send_res.is_err() {
                    let (mu, cv) = &*queue_w;
                    let mut q = mu.lock().unwrap_or_else(|e| e.into_inner());
                    q.in_flight.remove(&idx);
                    if let Some(cnt) = q.stream_inflight.get_mut(&stream_id) {
                        *cnt = cnt.saturating_sub(1);
                    }
                    if !q.acked[idx] {
                        q.pending.push_front(idx);
                        shared_w.retries.fetch_add(1, Ordering::Relaxed);
                    }
                    cv.notify_all();
                    break;
                }
            }
            let _ = write_stream.shutdown(std::net::Shutdown::Write);
        }));
    }

    Box::into_raw(Box::new(DpHandle {
        shared,
        wake,
        wake_mu,
        threads: Some(threads),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn vaulty_dp_status(handle: *const DpHandle, out: *mut DpStats) -> i32 {
    if handle.is_null() || out.is_null() {
        return -1;
    }
    let h = &*handle;
    *out = h.shared.snapshot();
    0
}

#[no_mangle]
pub unsafe extern "C" fn vaulty_dp_pause(handle: *const DpHandle, paused: i32) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = &*handle;
    h.shared.paused.store(paused != 0, Ordering::Release);
    let _g = h.wake_mu.lock().unwrap_or_else(|e| e.into_inner());
    h.wake.notify_all();
    0
}

#[no_mangle]
pub unsafe extern "C" fn vaulty_dp_cancel(handle: *const DpHandle) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = &*handle;
    h.shared.cancelled.store(true, Ordering::Release);
    h.shared.paused.store(false, Ordering::Release);
    let _g = h.wake_mu.lock().unwrap_or_else(|e| e.into_inner());
    h.wake.notify_all();
    0
}

#[no_mangle]
pub unsafe extern "C" fn vaulty_dp_copy_bitmask(
    handle: *const DpHandle,
    out_ptr: *mut u8,
    out_len: usize,
) -> i32 {
    if handle.is_null() || (out_ptr.is_null() && out_len > 0) {
        return -1;
    }
    let h = &*handle;
    let bm = &h.shared.bitmask;
    let out = std::slice::from_raw_parts_mut(out_ptr, out_len);
    out.fill(0);
    for (i, atom) in bm.iter().enumerate() {
        if atom.load(Ordering::Acquire) == 1 {
            let bi = i >> 3;
            if bi < out.len() {
                out[bi] |= 1 << (i & 7);
            }
        }
    }
    0
}

#[no_mangle]
pub unsafe extern "C" fn vaulty_dp_free(handle: *mut DpHandle) {
    if !handle.is_null() {
        drop(Box::from_raw(handle));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;

    #[test]
    fn dp_loopback_raw_encrypted_and_compressed() {
        let tmp = std::env::temp_dir().join(format!("vaulty_dp_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();

        let src_bin = tmp.join("bin64.bin");
        let mut block = vec![0u8; 1024 * 1024];
        let mut x = 0x1234_5678u32;
        for b in &mut block {
            x = x.wrapping_mul(1664525).wrapping_add(1013904223);
            *b = (x >> 24) as u8;
        }
        let mut f = File::create(&src_bin).unwrap();
        for _ in 0..64 {
            f.write_all(&block).unwrap();
        }
        drop(f);
        let src_size = 64 * 1024 * 1024u64;
        let chunk_size = 4 * 1024 * 1024usize;
        let total_chunks = 16usize;
        let key = [0x5Au8; 32];

        for (label, encrypt) in [("raw", 0), ("aes256_gcm", 1)] {
            let dest = tmp.join(format!("out_{label}.bin"));
            let c_src = std::ffi::CString::new(src_bin.to_str().unwrap()).unwrap();
            let c_dest = std::ffi::CString::new(dest.to_str().unwrap()).unwrap();
            let c_host = std::ffi::CString::new("127.0.0.1").unwrap();
            let mut port = 0u16;

            let t0 = Instant::now();
            let recv_h = unsafe {
                vaulty_dp_recv_start(
                    c_dest.as_ptr(),
                    src_size,
                    chunk_size,
                    total_chunks,
                    key.as_ptr(),
                    encrypt,
                    std::ptr::null(),
                    0,
                    8,
                    4 * 1024 * 1024,
                    &mut port,
                )
            };
            assert!(!recv_h.is_null() && port > 0);
            let send_h = unsafe {
                vaulty_dp_send_start(
                    c_src.as_ptr(),
                    c_host.as_ptr(),
                    port,
                    src_size,
                    chunk_size,
                    total_chunks,
                    key.as_ptr(),
                    encrypt,
                    1,
                    std::ptr::null(),
                    0,
                    4,
                    2,
                    4 * 1024 * 1024,
                )
            };
            assert!(!send_h.is_null());

            let mut s_stats = DpStats::default();
            let mut r_stats = DpStats::default();
            loop {
                unsafe {
                    vaulty_dp_status(send_h, &mut s_stats);
                    vaulty_dp_status(recv_h, &mut r_stats);
                }
                if s_stats.state >= STATE_COMPLETED && r_stats.state >= STATE_COMPLETED {
                    break;
                }
                thread::sleep(Duration::from_millis(5));
            }
            let elapsed = t0.elapsed().as_secs_f64();
            assert_eq!(s_stats.state, STATE_COMPLETED);
            assert_eq!(r_stats.state, STATE_COMPLETED);
            assert_eq!(s_stats.retries, 0);
            unsafe {
                vaulty_dp_free(send_h);
                vaulty_dp_free(recv_h);
            }
            let src_hash = Sha256::digest(std::fs::read(&src_bin).unwrap());
            let dst_hash = Sha256::digest(std::fs::read(&dest).unwrap());
            assert_eq!(src_hash, dst_hash);
            eprintln!(
                "RUST_DP 64MB [{label}]: {:.1} ms -> {:.0} MB/s (wire={} B, caps=0x{:x})",
                elapsed * 1000.0,
                64.0 / elapsed,
                s_stats.wire_bytes,
                vaulty_dp_capabilities(),
            );
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }
}

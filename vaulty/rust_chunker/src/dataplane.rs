//! Native multi-threaded, zero-copy TCP + file data plane for Vaulty Direct Share.
//!
//! Features:
//! - Multi-medium simultaneous striping across comma-separated target hosts (e.g. Wi-Fi + USB)
//! - Full-duplex pipelined writer + ACK-reader threads with EWMA speed tracking & tail hedging
//! - Coalesced `write_vectored` (`IoSlice`) writes + `SO_SNDBUF`/`SO_RCVBUF` + `TCP_NODELAY`
//! - Linux/Android `posix_fallocate` contiguous preallocation + single `sync_data()` barrier
//! - Linux/Android `sendfile(2)` zero-copy fast path for raw unencrypted Turbo chunks
//! - Single-pass `fast_chunk_hash_64` + entropy probe + in-place `LZ4` (fast/mid links)
//!   or pure-Rust `Deflate` (`flate2`/`miniz_oxide`, slow `< 25 MB/s` links)
//! - Runtime hardware-accelerated `AES-256-GCM` (`AES-NI`/`PCLMULQDQ` on x86_64,
//!   `ARMv8 AES`+`PMULL` on Android/Linux aarch64 via `getauxval`)

use aes_gcm::aead::{AeadInPlace, KeyInit};
use aes_gcm::{Aes256Gcm, Nonce, Tag};
use direct_share_core::compression::{
    is_likely_compressible, lz4_compress_block_into, lz4_decompress_block_into,
};
use direct_share_core::fast_chunk_hash_64;
use flate2::read::DeflateDecoder;
use flate2::write::DeflateEncoder;
use flate2::Compression;
use sha2::{Digest, Sha256};
use xxhash_rust::xxh3::xxh3_64;
use std::collections::{HashMap, HashSet, VecDeque};
use std::ffi::{c_void, CStr};
use std::fs::{File, OpenOptions};
use std::io::{ErrorKind, IoSlice, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream, ToSocketAddrs};
use std::os::raw::c_char;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicU8, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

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
const FLAG_DEFLATE: u32 = 2;
const FLAG_CODEC_MASK: u32 = 0xFF;
const FLAG_HASH_XXH3: u32 = 0x100;

/// `compress_mode`: low byte `0 = None`, `1 = LZ4`, `2 = Deflate`; bit 8 (`0x100`) = `XXH3-64` hash.
const COMP_NONE: i32 = 0;
#[cfg(test)]
const COMP_LZ4: i32 = 1;
const COMP_DEFLATE: i32 = 2;
const OPT_HASH_XXH3: i32 = 0x100;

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
    pub hedges: u64,
}

struct SharedState {
    state: AtomicU64,
    paused: AtomicBool,
    cancelled: AtomicBool,
    synced: AtomicBool,
    bytes_done: AtomicU64,
    chunks_done: AtomicU64,
    wire_bytes: AtomicU64,
    compressed_chunks: AtomicU64,
    raw_chunks: AtomicU64,
    retries: AtomicU64,
    error_code: AtomicU64,
    hedges: AtomicU64,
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
            synced: AtomicBool::new(false),
            bytes_done: AtomicU64::new(0),
            chunks_done: AtomicU64::new(0),
            wire_bytes: AtomicU64::new(0),
            compressed_chunks: AtomicU64::new(0),
            raw_chunks: AtomicU64::new(0),
            retries: AtomicU64::new(0),
            error_code: AtomicU64::new(0),
            hedges: AtomicU64::new(0),
            bitmask,
        }
    }

    fn sync_once(&self, file: &File) {
        if self
            .synced
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
        {
            let _ = file.sync_data();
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
            hedges: self.hedges.load(Ordering::Relaxed),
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
fn encode_frame_header(
    out: &mut [u8; FRAME_HDR_LEN],
    frame_type: u8,
    payload_len: usize,
    nonce: &[u8; 12],
) {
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

/// Coalesces `hdr` + `body` into a single `write_vectored` syscall (handles short writes).
fn write_vectored_all(stream: &mut TcpStream, mut hdr: &[u8], mut body: &[u8]) -> std::io::Result<()> {
    while !hdr.is_empty() || !body.is_empty() {
        let res = if hdr.is_empty() {
            stream.write(body)
        } else if body.is_empty() {
            stream.write(hdr)
        } else {
            let bufs = [IoSlice::new(hdr), IoSlice::new(body)];
            stream.write_vectored(&bufs)
        };
        match res {
            Ok(0) => return Err(std::io::Error::new(ErrorKind::WriteZero, "socket closed")),
            Ok(n) => {
                if n <= hdr.len() {
                    hdr = &hdr[n..];
                } else {
                    let rem = n - hdr.len();
                    hdr = &[];
                    body = &body[rem..];
                }
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn async_flush_range(file: &File, offset: u64, len: u64) {
    use std::os::unix::io::AsRawFd;
    extern "C" {
        fn sync_file_range(fd: i32, offset: i64, nbytes: i64, flags: u32) -> i32;
    }
    const SYNC_FILE_RANGE_WRITE: u32 = 2;
    if len > 0 && offset <= i64::MAX as u64 && len <= i64::MAX as u64 {
        unsafe {
            sync_file_range(file.as_raw_fd(), offset as i64, len as i64, SYNC_FILE_RANGE_WRITE);
        }
    }
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
fn async_flush_range(_file: &File, _offset: u64, _len: u64) {}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn preallocate_file(file: &File, file_size: u64) -> std::io::Result<()> {
    use std::os::unix::io::AsRawFd;
    extern "C" {
        fn posix_fallocate(fd: i32, offset: i64, len: i64) -> i32;
    }
    if file_size > 0 && file_size <= i64::MAX as u64 {
        let rc = unsafe { posix_fallocate(file.as_raw_fd(), 0, file_size as i64) };
        if rc == 0 {
            return Ok(());
        }
    }
    file.set_len(file_size)
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
fn preallocate_file(file: &File, file_size: u64) -> std::io::Result<()> {
    file.set_len(file_size)
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn hint_readahead(file: &File, file_size: u64) {
    use std::os::unix::io::AsRawFd;
    extern "C" {
        fn posix_fadvise(fd: i32, offset: i64, len: i64, advice: i32) -> i32;
    }
    const POSIX_FADV_WILLNEED: i32 = 3;
    if file_size > 0 && file_size <= i64::MAX as u64 {
        unsafe {
            posix_fadvise(file.as_raw_fd(), 0, file_size as i64, POSIX_FADV_WILLNEED);
        }
    }
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
fn hint_readahead(_file: &File, _file_size: u64) {}

/// Zero-copy kernel `sendfile(2)` helper (bypasses userspace→kernel socket copy for raw chunks).
#[cfg(any(target_os = "linux", target_os = "android"))]
fn send_file_range_raw(
    stream: &mut TcpStream,
    file: &File,
    hdr: &[u8],
    offset: u64,
    len: usize,
) -> std::io::Result<()> {
    use std::os::unix::io::AsRawFd;
    extern "C" {
        fn sendfile(out_fd: i32, in_fd: i32, offset: *mut i64, count: usize) -> isize;
    }
    stream.write_all(hdr)?;
    let out_fd = stream.as_raw_fd();
    let in_fd = file.as_raw_fd();
    let mut off = offset as i64;
    let mut rem = len;
    while rem > 0 {
        let n = unsafe { sendfile(out_fd, in_fd, &mut off, rem) };
        if n > 0 {
            rem -= n as usize;
        } else if n == 0 {
            return Err(std::io::Error::new(ErrorKind::WriteZero, "sendfile eof"));
        } else {
            let err = std::io::Error::last_os_error();
            if err.kind() == ErrorKind::Interrupted {
                continue;
            }
            return Err(err);
        }
    }
    Ok(())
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
            Ok(0) => return Err(std::io::Error::new(ErrorKind::UnexpectedEof, "short read")),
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
            return Err(std::io::Error::new(ErrorKind::UnexpectedEof, "short read"));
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

fn read_exact_cancellable(
    stream: &mut TcpStream,
    buf: &mut [u8],
    shared: &SharedState,
) -> Result<bool, std::io::Error> {
    let mut off = 0usize;
    while off < buf.len() {
        if shared.cancelled.load(Ordering::Acquire)
            || shared.state.load(Ordering::Acquire) >= STATE_COMPLETED
        {
            return Ok(false);
        }
        match stream.read(&mut buf[off..]) {
            Ok(0) => return Err(std::io::Error::new(ErrorKind::UnexpectedEof, "eof")),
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
    let mut body = [0u8; 21];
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
    write_vectored_all(stream, &hdr, &body[..payload_len])
}

struct InFlightMeta {
    owner: u16,
    started: Instant,
    bytes: usize,
}

struct SenderQueue {
    pending: VecDeque<usize>,
    in_flight: HashMap<usize, Vec<InFlightMeta>>,
    hedged: HashSet<usize>,
    stream_inflight: HashMap<u16, usize>,
    stream_ewma_bps: HashMap<u16, f64>,
    stream_acks: HashMap<u16, u64>,
    pruned_streams: HashSet<u16>,
    acked: Vec<bool>,
    acked_count: usize,
    active_streams: usize,
}

impl SenderQueue {
    fn best_fast_bps(&self) -> f64 {
        self.stream_ewma_bps
            .iter()
            .filter(|(sid, _)| {
                !self.pruned_streams.contains(sid)
                    && self.stream_acks.get(sid).copied().unwrap_or(0) >= 2
            })
            .map(|(_, &bps)| bps)
            .fold(0.0f64, f64::max)
    }

    fn maybe_prune_slow_stream(&mut self, stream_id: u16) -> bool {
        if self.pruned_streams.contains(&stream_id) {
            return true;
        }
        let unpruned_active = self.active_streams.saturating_sub(self.pruned_streams.len());
        if unpruned_active < 2 {
            return false;
        }
        let best_bps = self.best_fast_bps();
        if best_bps < 5.0 * 1024.0 * 1024.0 {
            return false;
        }
        let my_acks = self.stream_acks.get(&stream_id).copied().unwrap_or(0);
        if my_acks >= 2 {
            if let Some(&my_bps) = self.stream_ewma_bps.get(&stream_id) {
                if best_bps > my_bps.max(64.0 * 1024.0) * 15.0 {
                    self.pruned_streams.insert(stream_id);
                    return true;
                }
            }
        }
        false
    }

    fn pick_tail_hedge(&mut self, stream_id: u16, total_chunks: usize) -> Option<usize> {
        if self.active_streams < 2
            || self.acked_count >= total_chunks
            || self.pruned_streams.contains(&stream_id)
        {
            return None;
        }
        let my_bps = self
            .stream_ewma_bps
            .get(&stream_id)
            .copied()
            .unwrap_or(20.0 * 1024.0 * 1024.0)
            .max(512.0 * 1024.0);
        let fast_peer_exists = self.best_fast_bps() >= 5.0 * 1024.0 * 1024.0;
        let now = Instant::now();
        let queue_empty = self.pending.is_empty();
        let mut best: Option<(usize, f64)> = None;
        let mut newly_pruned: Vec<u16> = Vec::new();
        for (&idx, flights) in &self.in_flight {
            if self.acked[idx] || self.hedged.contains(&idx) {
                continue;
            }
            if flights.iter().any(|f| f.owner == stream_id) {
                continue;
            }
            let Some(first) = flights.first() else {
                continue;
            };
            let elapsed = now.duration_since(first.started).as_secs_f64();
            let owner_pruned = self.pruned_streams.contains(&first.owner);
            let owner_bps = self
                .stream_ewma_bps
                .get(&first.owner)
                .copied()
                .unwrap_or(10.0 * 1024.0 * 1024.0)
                .max(128.0 * 1024.0);
            // If a slow secondary link hasn't finished a chunk in >= 0.50s while a fast link
            // (>= 5 MB/s) is running, prune that link so it stops hurting combo throughput!
            let inferred_bps = (first.bytes as f64) / elapsed.max(0.001);
            if !owner_pruned
                && fast_peer_exists
                && elapsed >= 0.50
                && my_bps >= 5.0 * 1024.0 * 1024.0
                && my_bps > inferred_bps * 15.0
                && self.active_streams.saturating_sub(self.pruned_streams.len() + newly_pruned.len()) >= 2
            {
                newly_pruned.push(first.owner);
            }
            let owner_now_pruned = owner_pruned || newly_pruned.contains(&first.owner);
            // When queue still has chunks, immediately rescue chunks from pruned or clearly slow streams.
            if !queue_empty
                && !owner_now_pruned
                && (elapsed < 1.5 || owner_bps >= 2.0 * 1024.0 * 1024.0)
            {
                continue;
            }
            if queue_empty && !owner_now_pruned && elapsed < 0.030 {
                continue;
            }
            let owner_rem = ((first.bytes as f64) / owner_bps - elapsed).max(0.0);
            let my_eta = (first.bytes as f64) / my_bps;
            let worth_it = owner_now_pruned
                || owner_rem > my_eta * 1.35
                || (elapsed > 1.5 && my_bps > owner_bps * 3.0);
            if worth_it && best.map(|(_, s)| elapsed > s).unwrap_or(true) {
                best = Some((idx, elapsed));
            }
        }
        for sid in newly_pruned {
            self.pruned_streams.insert(sid);
        }
        if let Some((idx, _)) = best {
            let sz = self
                .in_flight
                .get(&idx)
                .and_then(|v| v.first())
                .map(|f| f.bytes)
                .unwrap_or(0);
            self.hedged.insert(idx);
            self.in_flight.entry(idx).or_default().push(InFlightMeta {
                owner: stream_id,
                started: now,
                bytes: sz,
            });
            *self.stream_inflight.entry(stream_id).or_insert(0) += 1;
            return Some(idx);
        }
        None
    }
}

/// Returns capability bitmask:
/// - bit 0 (1): native multi-threaded TCP/file data plane available
/// - bit 1 (2): hardware AES acceleration detected (`AES-NI` / ARMv8 `AES`+`PMULL`)
/// - bit 2 (4): hardware SHA-256 acceleration detected (`SHA-NI` / ARMv8 `SHA2`)
/// - bit 3 (8): Deflate slow-link codec + multi-host striping + tail hedging supported (`dp v2`)
/// - bit 4 (16): `XXH3-64` + `BLAKE3` + `FastCDC` delta sync + `sync_file_range` (`dp v3`)
#[no_mangle]
pub extern "C" fn vaulty_dp_capabilities() -> u32 {
    let mut caps = 1u32 | 8u32 | 16u32;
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
    if preallocate_file(&file, file_size).is_err() {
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
    let mut pre_chunks = 0u64;
    let mut pre_bytes = 0u64;
    for i in 0..total_chunks {
        if shared.bitmask[i].load(Ordering::Relaxed) == 1 {
            pre_chunks += 1;
            let start = (i as u64) * (chunk_size as u64);
            pre_bytes += file_size.saturating_sub(start).min(chunk_size as u64);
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
                    let _ = stream.set_write_timeout(Some(Duration::from_secs(45)));

                    let shared_w = Arc::clone(&shared_acc);
                    let file_w = Arc::clone(&file);
                    workers.push(thread::spawn(move || {
                        let mut hs = [0u8; 38];
                        if !matches!(
                            read_exact_cancellable(&mut stream, &mut hs, &shared_w),
                            Ok(true)
                        ) {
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
                                _ => break,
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
                            if payload_len > 0
                                && !matches!(
                                    read_exact_cancellable(
                                        &mut stream,
                                        &mut wire_buf[..payload_len],
                                        &shared_w,
                                    ),
                                    Ok(true)
                                )
                            {
                                break;
                            }
                            shared_w
                                .wire_bytes
                                .fetch_add((FRAME_HDR_LEN + payload_len) as u64, Ordering::Relaxed);

                            if frame_type == FT_DONE {
                                if shared_w.chunks_done.load(Ordering::Acquire)
                                    >= total_chunks as u64
                                {
                                    shared_w.sync_once(&file_w);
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
                                let (ct_slice, tag_slice) =
                                    wire_buf[..payload_len].split_at_mut(ct_len);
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
                            let codec = flags & FLAG_CODEC_MASK;
                            let use_xxh3 = (flags & FLAG_HASH_XXH3) != 0;
                            let data_slice: &[u8] = if codec == FLAG_LZ4 {
                                if plain_buf.len() < orig_len {
                                    plain_buf.resize(orig_len, 0);
                                }
                                if lz4_decompress_block_into(
                                    body,
                                    &mut plain_buf[..orig_len],
                                    orig_len,
                                )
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
                            } else if codec == FLAG_DEFLATE {
                                if plain_buf.len() < orig_len {
                                    plain_buf.resize(orig_len, 0);
                                }
                                let mut dec = DeflateDecoder::new(body);
                                if dec.read_exact(&mut plain_buf[..orig_len]).is_err() {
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

                            let actual_hash = if use_xxh3 {
                                xxh3_64(data_slice)
                            } else {
                                fast_chunk_hash_64(data_slice)
                            };
                            if actual_hash != expected_hash {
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
                            // Kick off async background writeback every chunk so final sync_data() is tiny.
                            async_flush_range(&file_w, offset, orig_len as u64);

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
                                    shared_w.sync_once(&file_w);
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
                    thread::sleep(Duration::from_millis(8));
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

fn connect_dp_stream(
    addr: SocketAddr,
    auth_token: [u8; 32],
    stream_id: u16,
    socket_buf_bytes: i32,
) -> Option<(u16, TcpStream)> {
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_millis(750)).ok()?;
    tune_tcp_stream(&stream, socket_buf_bytes);
    let _ = stream.set_read_timeout(Some(Duration::from_millis(250)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(45)));

    let mut hs = [0u8; 38];
    hs[0..4].copy_from_slice(DP_MAGIC);
    hs[4..36].copy_from_slice(&auth_token);
    hs[36..38].copy_from_slice(&stream_id.to_be_bytes());
    stream.write_all(&hs).ok()?;
    let mut resp = [0u8; 1];
    stream.read_exact(&mut resp).ok()?;
    if resp[0] != 0 {
        return None;
    }
    Some((stream_id, stream))
}

/// Starts a native Rust multi-stream sender striping across **all** comma-separated hosts
/// in `host_ptr` (e.g. `"192.168.31.214,127.0.0.1"` for simultaneous Wi-Fi + USB!).
///
/// `auto_compress`: `0 = None`, `1 = LZ4`, `2 = Deflate (slow links < 25 MB/s)`.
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
    let (Ok(src_path), Ok(host_csv)) = (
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
    hint_readahead(&file, file_size);
    let file = Arc::new(file);

    // Resolve all unique target endpoints (comma-separated, e.g. Wi-Fi LAN + USB adb reverse).
    let mut addrs: Vec<SocketAddr> = Vec::new();
    let mut seen_hosts = HashSet::new();
    for raw in host_csv.split(',') {
        let h = raw.trim();
        if h.is_empty() || !seen_hosts.insert(h.to_string()) {
            continue;
        }
        if let Ok(mut iter) = (h, port).to_socket_addrs() {
            if let Some(a) = iter.next() {
                addrs.push(a);
            }
        }
    }
    if addrs.is_empty() {
        return std::ptr::null_mut();
    }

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

    // Round-robin streams across all resolved hosts and connect in parallel.
    let wanted = stream_count.clamp(1, 8) as usize;
    let inflight_cap = per_stream_inflight.clamp(1, 16) as usize;
    let plan: Vec<(u16, SocketAddr)> = (0..wanted)
        .map(|i| ((i + 1) as u16, addrs[i % addrs.len()]))
        .collect();
    let connected: Vec<(u16, TcpStream)> = thread::scope(|scope| {
        let handles: Vec<_> = plan
            .into_iter()
            .map(|(sid, addr)| {
                scope.spawn(move || connect_dp_stream(addr, auth_token, sid, socket_buf_bytes))
            })
            .collect();
        handles
            .into_iter()
            .filter_map(|h| h.join().ok().flatten())
            .collect()
    });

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
            hedged: HashSet::new(),
            stream_inflight: HashMap::new(),
            stream_ewma_bps: HashMap::new(),
            stream_acks: HashMap::new(),
            pruned_streams: HashSet::new(),
            acked,
            acked_count,
            active_streams: connected.len(),
        }),
        Condvar::new(),
    ));
    let encrypt = encrypt_chunks != 0;
    let comp_mode = auto_compress & 0xFF;
    let use_xxh3 = (auto_compress & OPT_HASH_XXH3) != 0;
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

                let now = Instant::now();
                let (mu, cv) = &*queue_r;
                let mut q = mu.lock().unwrap_or_else(|e| e.into_inner());
                if frame_type == FT_ACK && status == 0 {
                    if let Some(flights) = q.in_flight.remove(&idx) {
                        for f in flights {
                            if let Some(cnt) = q.stream_inflight.get_mut(&f.owner) {
                                *cnt = cnt.saturating_sub(1);
                            }
                            if f.owner == stream_id && f.bytes > 0 {
                                let dt = now.duration_since(f.started).as_secs_f64().max(0.0005);
                                let sample = (f.bytes as f64) / dt;
                                let prev = q.stream_ewma_bps.get(&stream_id).copied().unwrap_or(sample);
                                q.stream_ewma_bps.insert(stream_id, 0.7 * prev + 0.3 * sample);
                                *q.stream_acks.entry(stream_id).or_insert(0) += 1;
                            }
                        }
                    }
                    if !q.acked[idx] {
                        q.acked[idx] = true;
                        q.acked_count += 1;
                        shared_r.bitmask[idx].store(1, Ordering::Release);
                        let start = (idx as u64) * (chunk_size as u64);
                        let len = file_size.saturating_sub(start).min(chunk_size as u64);
                        shared_r.bytes_done.fetch_add(len, Ordering::Relaxed);
                        shared_r
                            .chunks_done
                            .store(q.acked_count as u64, Ordering::Release);
                        if q.acked_count >= total_chunks {
                            shared_r.state.store(STATE_COMPLETED, Ordering::Release);
                        }
                    }
                } else {
                    if let Some(flights) = q.in_flight.get_mut(&idx) {
                        flights.retain(|f| {
                            if f.owner == stream_id {
                                false
                            } else {
                                true
                            }
                        });
                        if flights.is_empty() {
                            q.in_flight.remove(&idx);
                        }
                    }
                    if let Some(cnt) = q.stream_inflight.get_mut(&stream_id) {
                        *cnt = cnt.saturating_sub(1);
                    }
                    if !q.acked[idx] && !q.in_flight.contains_key(&idx) {
                        q.pending.push_front(idx);
                        shared_r.retries.fetch_add(1, Ordering::Relaxed);
                    }
                }
                cv.notify_all();
            }

            // Re-queue chunks owned exclusively by this dying stream.
            let (mu, cv) = &*queue_r;
            let mut q = mu.lock().unwrap_or_else(|e| e.into_inner());
            let mut requeued = Vec::new();
            let mut empty_keys = Vec::new();
            let sq = &mut *q;
            let acked_ref = &sq.acked;
            for (&idx, flights) in &mut sq.in_flight {
                flights.retain(|f| f.owner != stream_id);
                if flights.is_empty() {
                    empty_keys.push(idx);
                    if !acked_ref[idx] {
                        requeued.push(idx);
                    }
                }
            }
            for idx in empty_keys {
                q.in_flight.remove(&idx);
            }
            for idx in requeued {
                q.pending.push_front(idx);
                shared_r.retries.fetch_add(1, Ordering::Relaxed);
            }
            q.stream_inflight.insert(stream_id, 0);
            q.pruned_streams.insert(stream_id);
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
            let mut comp_buf = if comp_mode != COMP_NONE {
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
                        // Auto-prune ultra-weak secondary links (>15x slower than fastest stream).
                        if q.maybe_prune_slow_stream(stream_id) {
                            if q.acked_count >= total_chunks {
                                shared_w.state.store(STATE_COMPLETED, Ordering::Release);
                                break None;
                            }
                            let (g, _) = cv
                                .wait_timeout(q, Duration::from_millis(50))
                                .unwrap_or_else(|e| e.into_inner());
                            q = g;
                            continue;
                        }
                        // Dynamically throttle slow links (< 2 MB/s -> 1 chunk, < 10 MB/s -> 2 chunks)
                        // so weak Wi-Fi streams never hoard tail chunks during Wi-Fi + USB combo!
                        let stream_cap = match q.stream_ewma_bps.get(&stream_id).copied() {
                            Some(bps) if bps < 2.0 * 1024.0 * 1024.0 => 1,
                            Some(bps) if bps < 10.0 * 1024.0 * 1024.0 => 2.min(inflight_cap),
                            _ => inflight_cap,
                        };
                        if !shared_w.paused.load(Ordering::Acquire) && my_inflight < stream_cap {
                            // Fast streams rescue pruned/stalled chunks immediately before popping pending!
                            if let Some(h_idx) = q.pick_tail_hedge(stream_id, total_chunks) {
                                shared_w.hedges.fetch_add(1, Ordering::Relaxed);
                                break Some(h_idx);
                            }
                            if let Some(idx) = q.pending.pop_front() {
                                if q.acked[idx] {
                                    continue;
                                }
                                let offset = (idx as u64) * (chunk_size as u64);
                                let sz = file_size.saturating_sub(offset).min(chunk_size as u64)
                                    as usize;
                                q.in_flight.entry(idx).or_default().push(InFlightMeta {
                                    owner: stream_id,
                                    started: Instant::now(),
                                    bytes: sz,
                                });
                                *q.stream_inflight.entry(stream_id).or_insert(0) += 1;
                                break Some(idx);
                            }
                        } else if !shared_w.paused.load(Ordering::Acquire) && my_inflight <= 1 {
                            if let Some(h_idx) = q.pick_tail_hedge(stream_id, total_chunks) {
                                shared_w.hedges.fetch_add(1, Ordering::Relaxed);
                                break Some(h_idx);
                            }
                        }
                        if q.acked_count >= total_chunks {
                            shared_w.state.store(STATE_COMPLETED, Ordering::Release);
                            break None;
                        }
                        let (g, _) = cv
                            .wait_timeout(q, Duration::from_millis(25))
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
                let hash64 = if use_xxh3 {
                    xxh3_64(raw_slice)
                } else {
                    fast_chunk_hash_64(raw_slice)
                };
                let hash_flag = if use_xxh3 { FLAG_HASH_XXH3 } else { 0 };

                let (frame_type, codec_flag, body_slice): (u8, u32, &[u8]) = if comp_mode != COMP_NONE
                    && orig_len >= 4096
                    && is_likely_compressible(raw_slice)
                {
                    if comp_mode == COMP_DEFLATE {
                        comp_buf.clear();
                        let ok = {
                            let mut enc = DeflateEncoder::new(&mut comp_buf, Compression::new(3));
                            enc.write_all(raw_slice).is_ok() && enc.finish().is_ok()
                        };
                        if ok && comp_buf.len() * 100 < orig_len * 92 {
                            shared_w.compressed_chunks.fetch_add(1, Ordering::Relaxed);
                            (FT_COMPRESSED_CHUNK, FLAG_DEFLATE, &comp_buf[..])
                        } else {
                            shared_w.raw_chunks.fetch_add(1, Ordering::Relaxed);
                            (FT_CHUNK, FLAG_RAW, raw_slice)
                        }
                    } else {
                        if comp_buf.len() < orig_len {
                            comp_buf.resize(orig_len, 0);
                        }
                        let budget = orig_len.saturating_mul(94) / 100;
                        if let Some(n) =
                            lz4_compress_block_into(raw_slice, &mut comp_buf[..budget])
                        {
                            shared_w.compressed_chunks.fetch_add(1, Ordering::Relaxed);
                            (FT_COMPRESSED_CHUNK, FLAG_LZ4, &comp_buf[..n])
                        } else {
                            shared_w.raw_chunks.fetch_add(1, Ordering::Relaxed);
                            (FT_CHUNK, FLAG_RAW, raw_slice)
                        }
                    }
                } else {
                    shared_w.raw_chunks.fetch_add(1, Ordering::Relaxed);
                    (FT_CHUNK, FLAG_RAW, raw_slice)
                };
                let flags = codec_flag | hash_flag;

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
                            write_vectored_all(&mut write_stream, &fhdr, &enc_buf[..total_wire])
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

                    #[cfg(any(target_os = "linux", target_os = "android"))]
                    {
                        if codec_flag == FLAG_RAW {
                            send_file_range_raw(
                                &mut write_stream,
                                &file_w,
                                &combined_hdr,
                                offset,
                                orig_len,
                            )
                            .or_else(|_| {
                                write_vectored_all(&mut write_stream, &combined_hdr, body_slice)
                            })
                        } else {
                            write_vectored_all(&mut write_stream, &combined_hdr, body_slice)
                        }
                    }
                    #[cfg(not(any(target_os = "linux", target_os = "android")))]
                    {
                        write_vectored_all(&mut write_stream, &combined_hdr, body_slice)
                    }
                };

                if send_res.is_err() {
                    let (mu, cv) = &*queue_w;
                    let mut q = mu.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some(flights) = q.in_flight.get_mut(&idx) {
                        flights.retain(|f| f.owner != stream_id);
                        if flights.is_empty() {
                            q.in_flight.remove(&idx);
                        }
                    }
                    if let Some(cnt) = q.stream_inflight.get_mut(&stream_id) {
                        *cnt = cnt.saturating_sub(1);
                    }
                    if !q.acked[idx] && !q.in_flight.contains_key(&idx) {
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

    #[test]
    fn dp_loopback_raw_encrypted_and_deflate_multihost() {
        let tmp = std::env::temp_dir().join(format!("vaulty_dp_v2_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();

        let src_bin = tmp.join("bin32.bin");
        let mut block = vec![0u8; 1024 * 1024];
        let mut x = 0x1234_5678u32;
        for b in &mut block {
            x = x.wrapping_mul(1664525).wrapping_add(1013904223);
            *b = (x >> 24) as u8;
        }
        let mut f = File::create(&src_bin).unwrap();
        for _ in 0..32 {
            f.write_all(&block).unwrap();
        }
        drop(f);

        let src_txt = tmp.join("log16.json");
        let line = b"{\"vaulty\":\"deflate-test\",\"ok\":true,\"payload\":\"abcdefghijkl123456\"}\n";
        let mut txt = Vec::with_capacity(16 * 1024 * 1024);
        while txt.len() + line.len() <= 16 * 1024 * 1024 {
            txt.extend_from_slice(line);
        }
        std::fs::write(&src_txt, &txt).unwrap();

        let key = [0x5Au8; 32];
        let cases = [
            ("raw_sendfile", &src_bin, 32 * 1024 * 1024u64, 0, COMP_NONE | OPT_HASH_XXH3, "127.0.0.1"),
            ("aes_gcm", &src_bin, 32 * 1024 * 1024u64, 1, COMP_LZ4 | OPT_HASH_XXH3, "127.0.0.1,127.0.0.1"),
            ("deflate_enc", &src_txt, txt.len() as u64, 1, COMP_DEFLATE | OPT_HASH_XXH3, "127.0.0.1"),
        ];

        for (label, src, size, enc, comp, hosts) in cases {
            let chunk_size = 1024 * 1024usize;
            let total_chunks = ((size as usize) + chunk_size - 1) / chunk_size;
            let dest = tmp.join(format!("out_{label}"));
            let c_src = std::ffi::CString::new(src.to_str().unwrap()).unwrap();
            let c_dest = std::ffi::CString::new(dest.to_str().unwrap()).unwrap();
            let c_host = std::ffi::CString::new(hosts).unwrap();
            let mut port = 0u16;

            let t0 = Instant::now();
            let recv_h = unsafe {
                vaulty_dp_recv_start(
                    c_dest.as_ptr(),
                    size,
                    chunk_size,
                    total_chunks,
                    key.as_ptr(),
                    enc,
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
                    size,
                    chunk_size,
                    total_chunks,
                    key.as_ptr(),
                    enc,
                    comp,
                    std::ptr::null(),
                    0,
                    4,
                    4,
                    4 * 1024 * 1024,
                )
            };
            assert!(!send_h.is_null());

            let mut ss = DpStats::default();
            let mut rs = DpStats::default();
            loop {
                unsafe {
                    vaulty_dp_status(send_h, &mut ss);
                    vaulty_dp_status(recv_h, &mut rs);
                }
                if ss.state >= STATE_FAILED || rs.state >= STATE_FAILED {
                    panic!("{label} failed ss={}({}) rs={}({})", ss.state, ss.error_code, rs.state, rs.error_code);
                }
                if ss.state >= STATE_COMPLETED && rs.state >= STATE_COMPLETED {
                    break;
                }
                thread::sleep(Duration::from_millis(2));
            }
            let elapsed = t0.elapsed().as_secs_f64();
            assert_eq!(ss.retries, 0);
            if label == "deflate_enc" {
                assert!(ss.compressed_chunks > 0);
                assert!(ss.wire_bytes < size / 10);
            }
            unsafe {
                vaulty_dp_free(send_h);
                vaulty_dp_free(recv_h);
            }
            let src_hash = Sha256::digest(std::fs::read(src).unwrap());
            let dst_hash = Sha256::digest(std::fs::read(&dest).unwrap());
            assert_eq!(src_hash, dst_hash, "hash mismatch on {label}");
            eprintln!(
                "RUST_DP_V2 [{label}]: {:.1} ms -> {:.0} MB/s (wire={} B, comp={}, raw={}, caps=0x{:x})",
                elapsed * 1000.0,
                (size as f64 / 1048576.0) / elapsed,
                ss.wire_bytes,
                ss.compressed_chunks,
                ss.raw_chunks,
                vaulty_dp_capabilities(),
            );
        }
        let _ = std::fs::remove_dir_all(&tmp);
    }
}

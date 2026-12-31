# Direct Share — Technical Gaps, Algorithms, References & Master Test Prompt

## 1. Technical Gaps & Practical Solutions

| Gap in Original Idea | Why It Breaks in Practice | Recommended Production Solution |
|---|---|---|
| Silent auto-create Wi-Fi AP & silent auto-connect | Android 10+, Windows 10/11, and Linux restrict silent AP switching without user consent and may drop internet | Use `LocalOnlyHotspot` (Android) / `WifiNetworkSpecifier` / NetworkManager D-Bus (Linux) / Wi-Fi Direct (Windows) **with guided user fallback** to shared LAN or USB tunnel when denied |
| Compressing the *entire* file before chunking | Doubles disk usage and adds huge latency before the first byte leaves on 1–2 GB files; wastes CPU on `.mp4/.jpg/.zip/.pdf` | **Per-chunk streaming adaptive compression** (LZ4 / Zstd on text/raw only; auto-bypass pre-compressed extensions & high-throughput USB 3.0 links) |
| Assuming Wi-Fi + USB always doubles speed | USB 2.0 / 2.4 GHz Wi-Fi share CPU/storage bottlenecks; single physical path can be double-counted | Measure **real ACK-ed throughput** per independent interface (`physical_key` dedup) and dynamically weight chunks by `ETA = (inFlight + size) / speed + rtt` |
| Fixed "estimated time" from interface theoretical speed | Reports `1s` on 2.4 GHz Wi-Fi whose real wire speed is `~3–5 MB/s` | Use conservative baseline (`5 MB/s` Android Wi-Fi, `25 MB/s` Desktop LAN) replaced by EWMA measured ACK-ed speed once transfer starts |
| Sending full QR payload with raw credentials | Risk of replay, eavesdropping, or stale AP credentials | Short-lived encrypted/signed **session descriptor** (`vaulty://ds1?...`, `<=180s` TTL) + ephemeral **X25519 ECDH + HKDF-SHA256 + AES-256-GCM + 6-digit SAS PIN** |
| Bluetooth for large file transfer | Classic BT / BLE tops out at `0.2–2 MB/s` | Use BLE strictly for **discovery & handshake hints**, never bulk payload when Wi-Fi or USB is available |
| Single-engine overwrite & traversal | Malicious sender could send `../../etc/passwd` or `CON.txt` | Sanitize every filename across POSIX/Windows rules and append collision suffixes (`name (1).ext`) before verification |
| Calling `Completed` on sender before receiver finishes writing | Receiver could crash during disk flush/checksum verify | Receiver emits authenticated **`COMPLETE_ACK`** only *after* flush + verification + checkpoint deletion |

---

## 2. Core Algorithms

### A. Adaptive Chunk Size (`direct_share_core/crates/core/src/chunking.rs`)
```text
base = <=4MB ? 256KiB : <=64MB ? 1MiB : <=256MB ? 4MiB : 8MiB
if estThroughput >= 150 MB/s: chunk = max(base, 4 MiB)
if estThroughput <= 10 MB/s and transports <= 1: chunk = min(base, 1 MiB)
if availableRam < 1024 MiB: chunk = min(chunk, 1 MiB)   // safe on 2–3 GB RAM phones
```

### B. Adaptive Compression Selection (`compression.rs`)
```text
if ext in {jpg, png, webp, mp4, mkv, mp3, zip, 7z, apk, pdf, ...}: NONE
else if throughput >= 120 MB/s: NONE   (network faster than compressor)
else if throughput >= 25 MB/s or cores < 4: LZ4
else: ZSTD (or Zlib/Gzip fallback when native crate not bundled)
```

### C. Multi-Transport Scheduler (`dynamic_scheduler.dart` / `scheduler.rs`)
- Track per-link EWMA throughput, RTT, `inFlightBytes`, and exponential error penalty.
- Spread initial chunks across **all** healthy links immediately:
  `score = (inFlight + size) / speedBps + rttSec + (inFlightMB * 0.05)`
- **Non-deadlocking timeout rescue:** never gate timeout recovery on `totalInFlight < maxInFlight`. If any chunk is un-ACKed for `>6s`, rescue it **once** (`maxHedgesPerChunk = 1`) on an alternate healthy link.

### D. Streaming Integrity & Final Verification
1. Per-chunk fast checksum (`FNV-1a 64-bit` / inline `streamHeaderBytes`) validates each chunk immediately before disk write and ACK.
2. Atomic `.vaulty-xfer` checkpoint persists `manifest + ChunkBitmask`.
3. On reconnect, receiver sends `BITMASK` after `APPROVE` so sender skips verified chunks.
4. Receiver flushes, verifies whole file, deletes checkpoint, and emits `COMPLETE_ACK`.

---

## 3. Existing Open-Source Projects to Reference

- **LocalSend** (`localsend/localsend`): Flutter cross-platform LAN sharing, REST/TLS protocol, clean Send/Receive UX.
- **Croc** (`schollz/croc`): PAKE-authenticated encrypted cross-platform transfer, parallel streams, resume.
- **Magic-Wormhole** (`magic-wormhole/magic-wormhole`): Human-readable SAS pairing and end-to-end encrypted direct transfer.
- **Syncthing (BEP)** (`syncthing/syncthing`): Robust block-level hashing, resume bitmasks, cross-OS filesystem safety.
- **zstd / lz4** (`facebook/zstd`, `lz4/lz4`): Industry-standard adaptive lossless compression.

---

## 4. Reusable Single Master Prompt (with Test Matrix)

```text
Upgrade and verify Vaulty's Direct Share feature across Android, Linux, and Windows
preserving Vaulty's existing Material 3 theme, tokens, and navigation:

1. Landing UI presents two primary modes: Receive and Send.
2. Receive mode:
   - Reads/caches device capabilities (CPU cores, RAM, storage speed, Wi-Fi/USB/Ethernet status).
   - Starts DS1 server on port 45789; attempts temporary Wi-Fi AP where OS permits, with clear guided fallback when restricted.
   - Displays a short-lived encrypted pairing link (`vaulty://ds1?...`, <=3 min TTL) and advertises on LAN.
   - Shows Incoming file approval dialog with Sender, File, Size, Paths, realistic Est. time, and AES-256-GCM 6-digit SAS PIN.
   - Streams chunks to safe storage (`Download/VaultyReceived` on Android, `~/Downloads/VaultyReceived` on Desktop), sends per-chunk ACKs, persists resume BITMASK, verifies final file, deletes checkpoint, and emits COMPLETE_ACK with total elapsed time.
3. Send mode:
   - Reads/caches local capabilities.
   - Offers (a) Pairing link / QR descriptor entry and (b) On-demand 4s Nearby Devices Refresh scan.
   - Connects over all independent enabled mediums (Wi-Fi LAN + USB tunnel + Ethernet), performs X25519 ECDH -> AES-256-GCM + matching 6-digit SAS PIN handshake.
   - Supports Pause / Resume / Cancel / Restart over encrypted wire frames.
   - Shows real ACK-ed speed, ETA, remaining chunks, compression mode, and total elapsed time.
4. Verification & Benchmarks (repeat 3-5x per case, record real numbers only, never fabricate):
   - File sizes: 10 MB, 100 MB, 1 GB
   - Transports: Only Wi-Fi (5/6 or 2.4 GHz), Only USB (2.0/3.x), Both (Wi-Fi + USB bonded)
   - Record: avg/peak MB/s, elapsed seconds, retries, CPU/RAM notes, and exact SHA-256 match.
```

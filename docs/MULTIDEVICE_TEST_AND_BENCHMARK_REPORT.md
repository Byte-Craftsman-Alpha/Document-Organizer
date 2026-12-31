# Vaulty Multi-Device Transfer Test & Benchmark Report

**Date:** 2026-12-31  
**Commit branch:** `main`  
**Test environment:**
- **Linux Desktop:** Zorin OS (`aditya-ZEB-NBC-4S`, `192.168.31.138`, 72 GB free)
- **Device A:** Samsung **SM-A217F** (`R58NC09V7JW`, LineageOS, USB 2.0 data cable + 2.4 GHz Wi-Fi `192.168.31.214`, 32 GB free)
- **Device B:** Xiaomi **Redmi Note 8** (`192.168.31.190`, Wireless ADB, 50 GB free)
- **Wi-Fi AP:** `AirFiber-m10mXp` (2.4 GHz 802.11n, `-66` to `-72 dBm`, 26–52 Mbps link speed)

---

## 1. End-to-End Transfer Verification (SHA-256)

### A. Linux Desktop (`MultiPathEngine`) → SM-A217F (Vaulty GUI, USB `adb forward`, 4 streams) — **PASSED (100%)**
- **File:** `vaulty_test_25mb.bin` (`26,214,400` bytes / 25 MiB, random bytes)
- **Saved path on SM-A217F:** `/storage/emulated/0/Download/VaultyReceived/vaulty_test_25mb.bin`
- **Chunks:** `25 / 25` (`100% Completed`, checkpoint `.vaulty-xfer` deleted automatically)
- **Elapsed:** `7.22s` (peak ACK-ed throughput: **`25.53 MB/s`**; included a 4s tail-chunk rescue at `22/25 → 25/25`)
- **Source SHA-256:** `4d9f7ea8ea7841ebcc560ef3ae32f63f59d91f2d937415fd9ec02351824781dd`
- **Received SHA-256:** `4d9f7ea8ea7841ebcc560ef3ae32f63f59d91f2d937415fd9ec02351824781dd` (**EXACT MATCH**)

### B. Redmi Note 8 → SM-A217F (Vaulty GUI ↔ Vaulty GUI, Wi-Fi LAN) — **DISCOVERY / APPROVAL / WATCHDOG VERIFIED; INTERRUPTED BY SM-A217F WI-FI → LTE DROP**
- **Discovery:** On-demand 4s scan cleanly discovered `SM-A217F` (`Ready to receive · 192.168.31.214`, `Max: ~5 MB/s · 8 cores`).
- **Approval dialog:** Displayed `From: Redmi Note 8`, `File: vaulty_test_25mb.bin`, `Size: 26.2 MB`, `Paths: Wi-Fi LAN`, `Est. time: 5s`, `Decline` / `Accept`.
- **Transfer & network drop:** Active transfer reached `3.4 MB/s` peak before `SM-A217F`'s 2.4 GHz Wi-Fi (`-70 dBm`, 26 Mbps) disconnected and fell back to `LTE` mid-transfer. Both devices cleanly aborted via the 20s watchdog (`Connection lost — no data received for 20s (check Wi-Fi).`) instead of hanging forever.

### C. Linux Desktop GUI (`Vaulty-Desktop-linux-x64.AppImage`)
- Verified launching cleanly on Zorin OS (`169 MB RSS`, zero runtime errors).
- *Note:* Headless root-window screenshot capture is blocked on this Wayland session, so no new Linux desktop window capture was added in this run.

---

## 2. Bugs Found & Fixed During Live Testing

| # | Bug Found Live | Root Cause | Fix Applied |
|---|---|---|---|
| 1 | Permanent stall at `4/25`, `8/25`, or `18/25` (even on USB!) | `DynamicScheduler.pollDispatches()` blocked timeout/hedge recovery whenever `totalInFlightBytes == maxInFlightBytes` (`8 MB`), causing permanent deadlock if a single chunk lagged | Added timeout rescue **without** blocking on `maxInFlightBytes`, tuned to **6s with max 1 rescue per chunk** (prevents duplicate flooding on 2.4 GHz Wi-Fi), and balanced initial chunk load across all streams |
| 2 | Bogus `1s` ETA on approval dialog | `CapabilityDetector` hardcoded `40.0 MB/s` for all Wi-Fi devices | Changed Android Wi-Fi baseline to realistic `5.0 MB/s` (`26.2 MB → ~5s` ETA) |
| 3 | Bogus `50.5 MB/s` sender speed vs `3.7 MB/s` real | Sender reported scheduler's hardcoded `15 MB/s × 4` burst estimate | Switched sender `aggregateSpeedBps` to **real ACK-ed bytes / elapsed wall time** |
| 4 | Transfer hung forever if Wi-Fi dropped | No stall/disconnect watchdog on sender or receiver | Added 20s stall watchdog (reset cleanly right after user taps **Accept**) |
| 5 | Both Android phones showed `localhost` | `Platform.localHostname` returns `localhost` on Android | Added `deviceName` method channel in `MainActivity.kt` returning `Build.MODEL` (`SM-A217F`, `Redmi Note 8`) |
| 6 | Received files hidden inside app temp dir | `Platform.environment['HOME']` is null on Android | Saves to `/storage/emulated/0/Download/VaultyReceived` (fallback: app external dir) |
| 7 | `1.5s` timeout rescue flooded `Raced: 32` duplicates | Too aggressive for 26 Mbps 2.4 GHz Wi-Fi | Raised timeout rescue to `6000 ms` with `maxHedgesPerChunk = 1` |

### Device-Specific Notes Observed
- **`SM-A217F` has `always_finish_activities = 1`** ("Don't keep activities" Developer Option ON). Opening Android's file picker destroys `MainActivity` and returns Vaulty to Home. Disable that Developer Option when sending *from* `SM-A217F`.
- **`SM-A217F` Wi-Fi radio** drops to `LTE` during sustained multi-stream bursts on 2.4 GHz (`-70 dBm`, 26 Mbps).
- **`_activeEngine` separation** (follow-up): split `_activeSendEngine` and `_activeReceiveEngine` in `transfer_screen.dart` so starting receive after a failed send always gets a fresh engine.

---

## 3. Real Benchmarks (`10 MB → 2 GB`)

### USB 2.0 Data Cable (`Linux Laptop ↔ SM-A217F`, `adb push` / `adb pull`)

| File Size | PUSH Time (s) | PUSH Speed (MB/s) | PULL Time (s) | PULL Speed (MB/s) | Status |
|---:|---:|---:|---:|---:|---|
| 10 MB | 0.49s | 20.23 MB/s | 0.29s | 34.70 MB/s | OK |
| 50 MB | 1.42s | 35.24 MB/s | 1.31s | 38.30 MB/s | OK |
| 100 MB | 2.84s | 35.26 MB/s | 2.78s | 35.97 MB/s | OK |
| 250 MB | 6.98s | 35.83 MB/s | 12.69s | 19.70 MB/s | OK |
| 500 MB | 14.27s | 35.05 MB/s | 25.49s | 19.62 MB/s | OK |
| 1024 MB (1 GB) | 38.47s | 26.62 MB/s | 51.95s | 19.71 MB/s | OK |
| 2048 MB (2 GB) | 67.34s | 30.41 MB/s | *aborted (>6m)* | — | PUSH OK |

### Wireless Baseline (`Linux Laptop ↔ Redmi Note 8` & Live App Wi-Fi)

| Path | File Size | Time | Throughput | Notes |
|---|---:|---:|---:|---|
| `adb push` over Wireless ADB → `Redmi Note 8` | 25 MiB | 9.38s | **2.70 MB/s** | Single-stream wireless ADB |
| `MultiPathEngine` (4 streams) → `SM-A217F` (USB `adb forward`) | 25 MiB | 7.22s | **25.53 MB/s peak** (3.46 MB/s w/ rescue) | **25/25 chunks, SHA-256 MATCH** |
| Live Vaulty GUI (`Redmi Note 8` → `SM-A217F`, Wi-Fi LAN) | 25 MiB | — | **3.4–3.7 MB/s peak** | Dropped to LTE mid-transfer |

### Throughput Graph (Measured USB 2.0 `SM-A217F`)

```mermaid
xychart-beta
    title "USB 2.0 Real Throughput (MB/s) vs File Size"
    x-axis ["10 MB", "50 MB", "100 MB", "250 MB", "500 MB", "1 GB", "2 GB"]
    y-axis "Speed (MB/s)" 0 --> 45
    bar [20.23, 35.24, 35.26, 35.83, 35.05, 26.62, 30.41]
    line [34.70, 38.30, 35.97, 19.70, 19.62, 19.71, 0]
```
*(Bars = `PUSH` MB/s, Line = `PULL` MB/s; `PULL 2 GB` was aborted and plotted as `0`.)*

### Transfer Time Graph (Measured USB 2.0 PUSH `SM-A217F`)

```mermaid
xychart-beta
    title "USB 2.0 PUSH Transfer Time (seconds) vs File Size"
    x-axis ["10 MB", "50 MB", "100 MB", "250 MB", "500 MB", "1 GB", "2 GB"]
    y-axis "Elapsed Time (s)" 0 --> 75
    line [0.49, 1.42, 2.84, 6.98, 14.27, 38.47, 67.34]
```

---

## 4. Step-by-Step Screenshots

| Step | Screenshot |
|---|---|
| 1. Redmi Note 8 discovers `SM-A217F` (real model name, `~5 MB/s`) | ![Redmi discovers SM-A217F](screenshots/multidevice/v3_03_redmi_discovered_sma217f.png) |
| 2. `SM-A217F` approval dialog (`From: Redmi Note 8`, `Est. time: 5s`) | ![SM-A217F approval dialog](screenshots/multidevice/v3_04_sma217f_approval.png) |
| 3. Linux Desktop → `SM-A217F` approval dialog (`Est. time: 5s`) | ![Desktop approval dialog](screenshots/multidevice/v2_02_sma217f_approval.png) |
| 4. Active transfer progress on `SM-A217F` (`3.4 MB/s`, `LTE` drop visible) | ![Active transfer progress](screenshots/multidevice/v3_05_sma217f_progress.png) |
| 5. **100% Completed** (`25/25 chunks`, saved to `Download/VaultyReceived/`, SHA-256 matched) | ![Completed transfer](screenshots/multidevice/v5_sma217f_100pct_completed.png) |
| 6. Watchdog error handling when Wi-Fi drops | ![Watchdog error](screenshots/multidevice/p2p_sma217f_done.png) |

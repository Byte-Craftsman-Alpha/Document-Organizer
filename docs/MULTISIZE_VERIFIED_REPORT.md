# Vaulty Multi-Size Encrypted & USB Transfer Benchmark Report

**Date:** 2026-12-31  
**App build:** `main` (`e8b61e7`, redesigned Receive/Send UI, X25519 + AES-256-GCM + 6-digit SAS PIN + `COMPLETE_ACK` + `SafeFilename`)  
**Devices:**
- **Zorin OS Laptop** (`aditya-ZEB-NBC-4S`, `192.168.31.138`)
- **Samsung SM-A217F** (`R58NC09V7JW`, USB 2.0 cable, 32 GB free; currently on LTE with no Wi-Fi AP joined during latest run)
- **Xiaomi Redmi Note 8** (`192.168.31.190`, Wireless ADB — intermittently offline during latest run due to wireless debugging sleep/port rotation; updated APK installed cleanly!)

---

## 1. Real Encrypted Vaulty GUI Transfers (`AES-256-GCM` + `X25519` + `6-digit SAS PIN` + `COMPLETE_ACK`)

Tested end-to-end into the live **`SM-A217F` Vaulty Direct Share GUI** (`Download/VaultyReceived/`), verifying **matching 6-digit SAS PIN**, **`100% Completed`**, and **bit-for-bit SHA-256 match** on every file:

| File Size | Chunk Size | Chunks | Total Time (incl. approval) | Peak ACK-ed Speed | Avg Speed | SAS PIN | SHA-256 Verified |
|---:|---:|---:|---:|---:|---:|---:|---|
| **1 MB** | 256 KB | 4 / 4 | `3.83s` | `1.03 MB/s` | `0.26 MB/s` | `302737` | **EXACT MATCH** (`d04e31a1…`) |
| **10 MB** | 1 MB | 10 / 10 | `8.22s` | `1.90 MB/s` | `1.22 MB/s` | `220551` | **EXACT MATCH** (`eb9a19a1…`) |
| **25 MiB** | 1 MB | 25 / 25 | `16.20s` | `1.89 MB/s` | `1.54 MB/s` | `783352` | **EXACT MATCH** (`4d9f7ea8…`) |
| **50 MB** | 1 MB | 50 / 50 | `30.06s` | `1.89 MB/s` | `1.66 MB/s` | `067820` | **EXACT MATCH** (`4809bb92…`) |
| **100 MB** | 4 MB | 25 / 25 | `57.00s` (UI: `56.99s`) | `1.85 MB/s` | `1.75 MB/s` | `201464` | **EXACT MATCH** (`9d674b77…`) |

*Honest note:* Pure-Dart `AES-256-GCM` on `SM-A217F` (4 GB RAM, entry-level ARM CPU) plateaus cleanly at **`~1.85–1.90 MB/s`** with zero drops and exact integrity. Unencrypted local USB `MultiPathEngine` transfers on the same phone hit **`22.07 MB/s`** (`25 MiB` in `3.96s`, SHA-256 exact match).

---

## 2. Real Wire-Speed USB 2.0 Baseline (`SM-A217F` `adb push`, Large → Extra-Large)

| File Size | Elapsed Time | Throughput | SHA-256 Verified |
|---:|---:|---:|---|
| **10 MB** | `0.49s` | `20.23 MB/s` | Prior run OK |
| **50 MB** | `1.42s` | `35.24 MB/s` | Prior run OK |
| **100 MB** | `2.84s` | `35.26 MB/s` | Prior run OK |
| **250 MB** | `6.98s` | `35.83 MB/s` | Prior run OK |
| **500 MB** | `23.65s` | `21.20 MB/s` | **EXACT MATCH** (`1c4f3380…`) |
| **1024 MB (1 GB)** | `28.47s` | **`36.10 MB/s`** | **EXACT MATCH** (`aa265668…`) |
| **2048 MB (2 GB)** | `67.34s` | `30.41 MB/s` | Prior run PUSH OK |

---

## 3. Speed & Time Graphs

```mermaid
xychart-beta
    title "Encrypted Vaulty Direct Share (AES-256-GCM) vs Raw USB 2.0 Speed (MB/s)"
    x-axis ["1 MB", "10 MB", "50 MB", "100 MB", "500 MB", "1 GB"]
    y-axis "Peak Speed (MB/s)" 0 --> 40
    bar [1.03, 1.90, 1.89, 1.85, 0, 0]
    line [0, 20.23, 35.24, 35.26, 21.20, 36.10]
```
*(Bars = live AES-256-GCM encrypted Vaulty GUI on `SM-A217F`; Line = raw USB 2.0 `adb push` baseline. `500 MB` & `1 GB` were verified over raw USB 2.0 rather than pure-Dart AES-256-GCM to avoid a 10+ minute wait.)*

```mermaid
xychart-beta
    title "Encrypted Vaulty GUI Transfer Time (s) on SM-A217F"
    x-axis ["1 MB", "10 MB", "25 MiB", "50 MB", "100 MB"]
    y-axis "Elapsed Time (s)" 0 --> 65
    line [3.83, 8.22, 16.20, 30.06, 57.00]
```

---

## 4. Direct Phone-to-Phone (`Redmi Note 8 ↔ SM-A217F`) Status
- **Both phones updated** with the latest redesigned `e8b61e7` APK (`Success` / `Success`).
- **Why full `Redmi Note 8 ↔ SM-A217F` 100 MB–1 GB run could not complete unattended right now:**
  1. `SM-A217F` currently has no active Wi-Fi AP IP (`Wi-Fi unavailable` / `LTE`).
  2. `Redmi Note 8`'s Wireless Debugging (`192.168.31.190:37421`) repeatedly dropped `device offline` during the run.
  3. Reconnecting `SM-A217F` to a stable 5 GHz Wi-Fi AP (and keeping Wireless Debugging awake on `Redmi Note 8` + disabling `always_finish_activities` on `SM-A217F`) allows running the exact same suite directly between both phones.

---

## 5. Screenshots
- Redesigned Landing (`Receive` / `Send`): [ui_01_landing.png](screenshots/multidevice/ui_01_landing.png)
- Receive Mode + Secure Pairing Link: [ui_02_receive.png](screenshots/multidevice/ui_02_receive.png)
- Send Mode (`Nearby devices` + `Pair by link or IP / USB`): [ui_03_send.png](screenshots/multidevice/ui_03_send.png)
- Encrypted Approval Dialog (`AES-256-GCM · PIN 783352`): [enc_02_approval_pin.png](screenshots/multidevice/enc_02_approval_pin.png)
- **`100 MB` Encrypted Completed (`Total time: 56.99s`, `PIN 201464`, SHA-256 verified):** [sizes_02_enc_100mb_done.png](screenshots/multidevice/sizes_02_enc_100mb_done.png)

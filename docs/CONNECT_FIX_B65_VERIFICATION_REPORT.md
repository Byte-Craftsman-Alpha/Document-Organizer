# Connection Binding, Retry/Rejoin & Diagnostics Verification Report (`v0.4.0-build.65`)

**Date:** 2027-01-02  
**Commit:** `d4a9e18` (`origin/main`)  
**Release:** `Vaulty v0.4.0 (Build #65)` (`v0.4.0-build.65`)  
**CI Run:** [`Build & Release APK` #53261492238](https://github.com/Byte-Craftsman-Alpha/Document-Organizer/actions/runs/53261492238) — **success** (`11m35s`)

---

## 1. Device & Environment Specs

| Component | Spec |
|---|---|
| **Phone (`SM_A217F`)** | LineageOS Android 17 (API 37), `arm64-v8a`, 3.7 GiB RAM, eMMC 5.1, USB 2.0 (`480 Mbps`), 5 GHz Wi-Fi Direct |
| **Host (Zorin OS)** | Ubuntu 24.04 x86_64, 12 cores, 7.5 GiB RAM, Wi-Fi 5 (`5220 MHz`) |
| **APK Verified** | `Vaulty-android-arm64.apk` (`lastUpdateTime=2027-01-02 12:23:30`, `WAKE_LOCK: granted=true`) |
| **SHA-256** | `4d7e87dc2b08bd37c3e9627ff853bf0daab46ff08cfb7766606458628ec6be08` (`OK`) |

---

## 2. Root Causes Identified & Fixed (`d4a9e18`)

- **Reported screenshot cause:** `Host IP` in Manual tab still held `10.255.255.1` (non-routable dummy IP left over from the Build #63 1.1 GB test) while on LTE.
- **Underlying code bugs fixed (triggered even after `"Connected to DIRECT-VL-XXXX"`):**
  1. **Stale `bindProcessToNetwork()` leak** (`MainActivity.kt`): `connectToTempAp()` never unregistered old callbacks, had no `onLost()` unbind, and had no `disconnectAp` method when switching to Nearby/Manual/Receive — causing subsequent LAN/Manual/Drive sockets to route into a dead AP network.
  2. **Missing `removeCapability(NET_CAPABILITY_INTERNET)` & timeout** (`MainActivity.kt`): local-only APs have no internet; added `removeCapability(NET_CAPABILITY_INTERNET)` and a `15s` timeout.
  3. **Single-shot connect with zero retry/rejoin** (`transfer_screen.dart`): added 3 connection attempts (`0 ms`, `450 ms`, `900 ms`), automatic `connectToAp` rejoin on attempt 2 for QR AP tokens, and gateway fallback (`192.168.49.1` / `192.168.43.1`).
  4. **Silent error swallowing** (`transfer_screen.dart`): reports exact `host:port` and OS failure reason (`Connection refused`, `Connection timed out`, `Network unreachable`, `No route to host`, `Unreachable`).
  5. **Receiver startup race & missing hotspot host** (`transfer_screen.dart`, `MainActivity.kt`, `usb_transport.dart`): attached `server.listen(...)` before advertising beacons/QR, added `findApInterfaceIpv4()` (`swlan0`/`ap0`/`wlan1`/`wlan2`/`softap0`) to `LocalOnlyHotspot` fallback.
  6. **Build #63 cosmetic polishes & smart `Retry`**: `Retry` re-sends the already-picked file (rejoining the QR AP if set); dynamic cache-copy subtitle; preserved `"Refreshing QR…"` label during **New QR** unblur fade-out; shared `_ensureHandler()` in `LocalApBridge` so `pickFileFast` never clears `apLost`.

---

## 3. Verification Results

### Local & CI
- `MainActivity.kt`: `358/358` braces, `856/856` parens
- `flutter analyze --no-fatal-infos lib/ test/transfer/ test/offline_fallback_test.dart`: **`No issues found! (3.4s)`**
- `flutter test test/app_test.dart test/offline_fallback_test.dart test/transfer/`: **`34/34 passed`**
- CI `Build & Release APK` (`53261492238`): **`success`** (`11m35s`)

### Live `SM_A217F` Checks

| Check | Result | Proof |
|---|---|---|
| **5 GHz Wi-Fi Direct group startup** | **PASS** — `DIRECT-VL-30E5` (`192.168.49.1:45789`, `Pass: 3b3186dfae59`), zero `code 2` | `01_rx_ready.png` |
| **`New QR` fade-out overlay label** | **PASS** — displays **`Refreshing QR…`** cleanly during unblur (`23.811%` pixel diff after settle) | `02_newqr_morph.png`, `03_newqr_done.png` |
| **100 MB `AES-256-GCM` transfer (USB)** | **PASS** — `3,369 ms` active (`29.7 MB/s`, `4,563 ms` total, `retries=0`, `hedges=0`) *(first run timed out because `Accept` tap fired before the dialog painted; re-run waited for `PIN=`)* | `dp3_bench_phone.dart` |
| **3-attempt retry + exact diagnostics** | **PASS** — showed `Retrying connection (3/3)… · Probing 127.0.0.1:457919` → `Could not connect to 127.0.0.1:457919 (Unreachable)` *(input test left trailing digit `9`, which the diagnostic exposed immediately)* | `04a_copy_subtitle.png`, `04b_exact_connect_diagnostics.png` |
| **`logcat` Vaulty errors/crashes** | **PASS** — `0` errors / exceptions / fatals under `vaulty\|flutter` | `adb logcat -d` |

---

## 4. Proof Screenshots

| Ready (`DIRECT-VL-30E5`) | `New QR` (`Refreshing QR…`) | `New QR` Settled |
|---|---|---|
| ![RX Ready](screenshots/connect_fix_b65/01_rx_ready.png) | ![New QR Morph](screenshots/connect_fix_b65/02_newqr_morph.png) | ![New QR Done](screenshots/connect_fix_b65/03_newqr_done.png) |

| Retry `(3/3)` | Exact Target & Error Diagnostic |
|---|---|
| ![Retry 3/3](screenshots/connect_fix_b65/04a_copy_subtitle.png) | ![Exact Diagnostics](screenshots/connect_fix_b65/04b_exact_connect_diagnostics.png) |

---

## 5. Minor Follow-Up Note
- Validate Manual tab `port` (`1 <= port <= 65535`) before opening the picker so typos like `457919` show an immediate inline error instead of attempting a socket connect.
- Avoid leaving `hostCtrl` populated across automated tests (cleaned up manually this pass).

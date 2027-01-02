# UX, AP-Gated QR, Fast Picker & Offline Cache Verification Report (`v0.4.0-build.63`)

**Date:** 2027-01-02  
**Commit:** `c4ac24d` (`origin/main`)  
**Release:** `Vaulty v0.4.0 (Build #63)` (`v0.4.0-build.63`)  
**CI Run:** [`Build & Release APK` #53256350139](https://github.com/Byte-Craftsman-Alpha/Document-Organizer/actions/runs/53256350139) — **success** (`12m0s`)

---

## 1. Device & Environment Specs

| Component | Spec |
|---|---|
| **Phone (Receiver / Sender)** | Samsung Galaxy A21s (`SM_A217F`, `R58NC09V7JW`), LineageOS Android 17 (API 37), `arm64-v8a`, 3.7 GiB RAM, eMMC 5.1, USB 2.0 (`480 Mbps`), 5 GHz Wi-Fi Direct supported (`FEATURE_WIFI_DIRECT=yes`, `FEATURE_WIFI_AWARE=no`), 29 GB free |
| **Host (Zorin OS)** | Ubuntu 24.04 x86_64, 12 cores, 7.5 GiB RAM, Wi-Fi 5 (`5220 MHz`, `81 MBit/s` RX / `27 MBit/s` TX, `-79 dBm`) |
| **APK Verified** | `Vaulty-android-arm64.apk` (39 MB, `lastUpdateTime=2027-01-02 11:33:24`, `WAKE_LOCK: granted=true`) |
| **SHA-256** | `54f6dc9ac643ef4171389c07eb7cf0423cd3d4db221c5a9080a488d7fedf2200` (`OK`) |

---

## 2. Root Causes Found & Implemented (`c4ac24d`)

1. **AP-gated QR + zombie Wi-Fi Direct group recovery (`code 2` root cause)**
   - On `SM_A217F`, `adb shell dumpsys wifip2p` revealed that Vaulty's earlier group `DIRECT-VL-462E` stayed alive in Android's `WifiP2pService` after app restart while the in-memory `p2pGroupActive` flag reset to `false`. Calling `createGroup()` returned `BUSY (2)` and `LocalOnlyHotspot` collided with `ERROR_GENERIC (2)`.
   - `MainActivity.kt` now probes `requestGroupInfo` first (reusing live `DIRECT-VL-*` groups with a non-empty passphrase, removing stale ones, retrying once on `BUSY`, and waiting `400 ms` after `removeGroup` before falling back to `LocalOnlyHotspot`).
   - `transfer_screen.dart` now gates `_apReady` strictly on `_apInfo?.active == true` (or explicit user **Use same Wi-Fi** opt-in), keeping the QR blurred and locked with **Retry AP** and **Use same Wi-Fi** buttons if AP creation fails.
2. **Single crisp blur → clear morph & stable QR**
   - `_startTempAp()` holds `_apStarting = true` through the `450 ms` interface IP wait and token refresh so the QR sharpens **once** with the final AP credentials and never mutates afterward.
   - Tapping **New QR** blurs the QR (`300 ms`), swaps the token while blurred, and morphs smoothly back to crisp (`360 ms`, `Curves.easeOutCubic`).
3. **Fast >1 GB sender file selection (`pickFileFast`)**
   - Added native `ACTION_OPEN_DOCUMENT` picker with `resolveRealPath()` fast path (`isFile && canRead()`), streaming fallback emitting live `pickProgress` events every `120 ms` for virtual / scoped URIs, and an immediate progress card in `transfer_screen.dart`.
4. **Offline-first cached vault access**
   - `DriveAccountVerifier.verify()` lowered timeout `30s → 6s` and maps network errors to `DriveOfflineFailure` (preventing `_verify` from revoking valid tokens).
   - `GoogleIdentity.token()` maps non-auth failures (`!invalid_grant/revoked/consent/user_recoverable`) to `DriveOfflineFailure` across both warm (`_user != null`) and cold restored (`_user == null`) sessions with `6s` timeouts.
   - `DriveApi` non-media `GET` timeout lowered `12s → 6s`, and `DriveSearchRepository.saved()` now caches saved searches for offline reads.

---

## 3. Local & CI Verification

- `flutter analyze --no-fatal-infos lib/ test/transfer/ test/offline_fallback_test.dart`: **`No issues found! (3.8s)`**
- `flutter test test/app_test.dart test/account_verifier_test.dart test/cache_test.dart test/session_persistence_test.dart test/offline_fallback_test.dart test/transfer/`: **`52/52 passed`** (including 4 new tests in `vaulty/test/offline_fallback_test.dart`)
- `flutter build web --release -t lib/main_demo.dart --no-wasm-dry-run`: **`Built build/web` (`36.1s`)**
- `MainActivity.kt` balance check: `341/341` braces, `813/813` parens
- GitHub Actions `Build & Release APK` (`53256350139`): **`success`** (`12m0s`)

---

## 4. Live `SM_A217F` Verification Flow & Results

### Exact Test Flow
```bash
# Install release APK from GitHub Releases
gh release download v0.4.0-build.63 -p "Vaulty-android-arm64.apk" -p "Vaulty-android-arm64.apk.sha256" -D out/latest-b63
(cd out/latest-b63 && sha256sum -c Vaulty-android-arm64.apk.sha256)
adb -s R58NC09V7JW install -r out/latest-b63/Vaulty-android-arm64.apk

# Transfer + 2-way cancel test via USB adb forward
adb -s R58NC09V7JW forward tcp:45799 tcp:45789
dart --packages=.dart_tool/package_config.json scratch/dp3_bench_phone.dart 127.0.0.1 scratch/cancel_test_400mb.bin enc 0 45799

# Cleanup executed after testing
adb -s R58NC09V7JW forward --remove tcp:45799
adb -s R58NC09V7JW shell "rm -f /sdcard/Download/vaulty_1p1gb_test.bin /sdcard/Download/VaultyReceived/cancel_test_*.bin /sdcard/v4_*.png /sdcard/ui*.xml"
```

### Measured Outcomes

| Check | Result | Evidence |
|---|---|---|
| **Offline cold launch (Home + quota)** | **PASS** — opened cached vault & quota (`6.3 GB / 5497.6 GB`, `Vaulty · 1.1 MB`, offline banner) on LTE with zero sign-out/error | `00_launch_home.png` |
| **Offline Documents + thumbnail decrypt** | **PASS** — decrypted & displayed cached `1000038778` (`1.1 MB`) offline | `00b_offline_documents.png` |
| **Zombie P2P group (`DIRECT-VL-462E`) recovery** | **PASS** — reused existing 5 GHz group (`192.168.49.1:45789`, `Pass: 852e9a5f9132`) with zero `code 2` error | `01_qr_initializing_blur.png`, `02_qr_ready_p2p.png` |
| **QR stability after sharpening** | **PASS** — `0.000%` pixel change (`02_qr_ready_p2p.png` → `02b_qr_stable_check.png`) | Pillow pixel diff (`160,620,560,1020`) |
| **`New QR` blur → swap → sharpen morph** | **PASS** — blurred mid-morph, `10.062%` pixel diff after settle (`02` → `04`) | `03_new_qr_blur_morph.png`, `04_new_qr_settled.png` |
| **200 MB `AES-256-GCM` transfer (USB)** | **PASS** — `34.1 MB/s` active (`5,871 ms`, `9,157 ms` total, `retries=0`, `hedges=0`) | `05_rx_approval_ripple.png` |
| **400 MB `AES-256-GCM` transfer (USB)** | **PASS** — `36.8 MB/s` active (`10,866 ms`, live peak `38.4 MB/s`, `retries=0`, `hedges=0`) | `06a_rx_streaming_stepper.png` |
| **2-way cancel attribution (receiver cancels)** | **PASS** — receiver shows `Cancelled by you (SM-A217F)`, sender exits with `state=cancelled err=Cancelled by SM-A217F (receiver)` | `06b_rx_cancelled.png` |
| **1.1 GB (`1.2 GB`) sender selection** | **PASS (with scoped-storage note)** — immediate progress card appeared (`83.9 MB / 1.2 GB` at `+350 ms` → `620.8 MB / 1.2 GB` at `+3.8 s`); zero blank screen, **zero** Vaulty crashes in `logcat` | `07_sender_1p1gb_instant_stepper.png`, `07b_sender_1p1gb_connect_result.png` |
| **`logcat` Vaulty errors/crashes** | **PASS** — `0` errors / exceptions / fatals under `vaulty\|flutter` | `adb logcat -d` |

---

## 5. Proof Screenshots

| Offline Launch (Home) | Offline Documents | QR Init (Blurred) | QR Ready (5 GHz P2P) |
|---|---|---|---|
| ![Offline Home](screenshots/ux_wireless_v4/00_launch_home.png) | ![Offline Docs](screenshots/ux_wireless_v4/00b_offline_documents.png) | ![QR Blur](screenshots/ux_wireless_v4/01_qr_initializing_blur.png) | ![QR Ready](screenshots/ux_wireless_v4/02_qr_ready_p2p.png) |

| `New QR` Blur Morph | `New QR` Settled | Approval + AirDrop Ripple | 5-Step Stream (`38.1 MB/s`) |
|---|---|---|---|
| ![New QR Morph](screenshots/ux_wireless_v4/03_new_qr_blur_morph.png) | ![New QR Settled](screenshots/ux_wireless_v4/04_new_qr_settled.png) | ![Ripple](screenshots/ux_wireless_v4/05_rx_approval_ripple.png) | ![Stepper](screenshots/ux_wireless_v4/06a_rx_streaming_stepper.png) |

| 2-Way Cancel Attribution | 1.1 GB Pick (`+350 ms`) | 1.1 GB Pick (`+3.8 s`) |
|---|---|---|
| ![Cancelled](screenshots/ux_wireless_v4/06b_rx_cancelled.png) | ![1.1 GB Start](screenshots/ux_wireless_v4/07_sender_1p1gb_instant_stepper.png) | ![1.1 GB Progress](screenshots/ux_wireless_v4/07b_sender_1p1gb_connect_result.png) |

---

## 6. Follow-Up Polish & Next Optimization Opportunities

1. **True zero-copy on Android 11–17 Scoped Storage**: On `SM_A217F` (API 37), `File("/storage/emulated/0/Download/...").canRead()` returned `false` under Scoped Storage, so `pickFileFast` used its live-progress streaming copy (~150 MB/s) instead of zero-copy. Opening `contentResolver.openFileDescriptor(uri, "r")` and passing the detached fd (or streaming chunks directly through the Rust engine from `ContentResolver`) eliminates even the 6–8s local copy for >1 GB files.
2. **Dynamic subtitle during cache copy**: When `_pickProgress != null`, update the subtitle in `transfer_screen.dart` from `"Local files open instantly without copying"` to `"Preparing local cache copy · Next: Connect & encrypt"`.
3. **Preserve `"Refreshing QR…"` text during morph fade-out**: Cache the overlay reason in state so the `360 ms` unblur fade-out after tapping **New QR** says `"Refreshing QR…"` instead of reverting to `"Creating sharing point…"` (visible in `03_new_qr_blur_morph.png`).
4. **Update `"Ready to scan"` header after unblur completes** (or tie header transition cleanly with `_qrMorphing`) for even tighter visual choreography.

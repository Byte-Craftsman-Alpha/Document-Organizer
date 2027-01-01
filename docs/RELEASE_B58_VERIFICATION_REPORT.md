# Vaulty `v0.4.0-build.58` Release Verification Report (`SM_A217F`)

- **Date**: 2027-01-02
- **Release Verified**: [`v0.4.0-build.58`](https://github.com/Byte-Craftsman-Alpha/Document-Organizer/releases/tag/v0.4.0-build.58) (`Vaulty v0.4.0 (Build #58)`)
- **Source Commit**: `dd5a9c2` (`fix(transfer): extend delta completeAck timeout to 90s; add DP v3.1 report and proof screenshots`)
- **Build Workflow**: `Build & Release APK` run `53202112388` (`success`, `10m3s`); `Continuous Integration` `53202112369` (`success`); `Deploy GitHub Pages` `53202112509` (`success`)
- **Device**: Samsung `SM_A217F` (`R58NC09V7JW`, `lineage_a21s`, Android 17 / API 37, `arm64-v8a`, USB 2.0 `480 Mbps`, eMMC 5.1)

---

## 1. Published Release Artifact Verification

Downloaded directly from GitHub Releases (`gh release download -p 'Vaulty-android-arm64.apk*'`), NOT from local build cache:

| Asset | Size | SHA-256 | Verified |
| --- | ---: | --- | :---: |
| `Vaulty-android-arm64.apk` | `39,863,595 B` (`39 MB`) | `23f0d960efa9754bccb328be76167fd09db8c9818a704de643b1d330ac2bf9cb` | `OK` |
| Bundled `lib/arm64-v8a/libdirect_share_core.so` | `320,272 B` | *(inside signed APK)* | `OK` |
| Bundled `lib/arm64-v8a/libvaulty_rust_chunker.so` | `552,264 B` | *(inside signed APK)* | `OK` |

- `adb -s R58NC09V7JW install -r out/latest-release/Vaulty-android-arm64.apk` → **`Success`**
- Package info: `versionName=0.4.0`, `versionCode=4`, `primaryCpuAbi=arm64-v8a`, `targetSdk=36`, `lastUpdateTime=2027-01-02 03:08:17`

---

## 2. App Health & UI Checks

- **Cold Launch (`pid=25023`)**: Instant startup; Google OAuth & Drive session preserved across upgrade (`6.3 GB of 5497.6 GB used`, `Vaulty · 1.1 MB`).
- **Documents Tab**: Synced document (`1000038778`, `1.1 MB`) and thumbnail rendered cleanly.
- **Direct Share Receive**: Opened cleanly, listening on `00000000:B2DD` (`45789`, state `0A`), QR code displayed.
- **`logcat` Error Scan**: **0** crashes, **0** `FATAL EXCEPTION`, **0** `AndroidRuntime`, **0** `FlutterError`, **0** `UnsatisfiedLinkError`, **0** `SIGSEGV`.

---

## 3. Live Transfer Verification Results (`Zorin OS → SM_A217F`)

| Test | Size | Transport / Mode | Active Time | Total Wall Time | Speed | Retries / Hedges | Exact Size / Status |
| --- | ---: | --- | ---: | ---: | ---: | :---: | --- |
| `100MB_usb_raw` | `100 MB` | USB 2.0 raw | `2,886 ms` | `4,012 ms` | **`34.7 MB/s`** | `0` / `0` | `completed` |
| `100MB_usb_enc` | `100 MB` | USB 2.0 `AES-256-GCM` | `2,922 ms` | `4,024 ms` | **`34.2 MB/s`** | `0` / `0` | `completed` |
| `500MB_combo_enc` | `500 MB` | Wi-Fi + USB `AES-256-GCM` | `14,656 ms` | `16,213 ms` | **`34.1 MB/s`** | `0` / `0` | `completed` |
| `delta_500_base` | `500 MB` | USB 2.0 `AES-256-GCM` | `12,981 ms` | `14,135 ms` | **`38.5 MB/s`*** | `0` / `0` | `524,288,000 B` |
| `delta_505_upd` | `505 MB` | USB 2.0 `AES-256-GCM` (auto-delta) | `14,306 ms` | `53,032 ms`† | `35.3 MB/s` | `0` / `4` | **`529,530,880 B` exact** |

*\*New all-time encrypted USB 2.0 record on `SM_A217F` (`38.5 MB/s`, beating raw unencrypted `adb push` `35.4 MB/s`).*
*†Honest finding: sender and receiver now stay synchronized cleanly (`53.0s` on both sides — confirming the `90s` `completeAck` fix!), but on `SM_A217F`'s budget eMMC 5.1 under heavy writeback immediately after the `500 MB` base write, computing the `500 MB` `FastCDC` signature inside `APPROVE` took ~`38s`. On slow Wi-Fi/hotspot (`0.3–5 MB/s`), `FastCDC` delta sync saves huge bandwidth and time; on fast USB 2.0 (`38 MB/s`), skipping auto-delta when the active link is USB (`>= 30 MB/s`) avoids that cold eMMC signature cost.*

- **Cleanup**: `LEFTOVER_B58=0` temp files on `SM_A217F`, `adb forward --list` empty, user files untouched.

---

## 4. Proof Screenshots (`SM_A217F`, `Vaulty v0.4.0 Build #58`)

| Home (OAuth Preserved) | Documents Tab | Receive Ready (`:45789`) | Transfer History (`5/5` Green) |
| :---: | :---: | :---: | :---: |
| ![Home](screenshots/release_b58_check/01_b58_home.png) | ![Documents](screenshots/release_b58_check/02_b58_documents.png) | ![Receive](screenshots/release_b58_check/03_b58_receive_ready.png) | ![History](screenshots/release_b58_check/04_b58_history.png) |

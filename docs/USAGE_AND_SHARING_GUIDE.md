# Vaulty — Usage & Cross-OS File Sharing Guide

This guide covers everyday usage of **Vaulty** on Android and step-by-step instructions for ultra-fast **Multi-Path Direct Share** between **Android, Linux, and Windows**.

---

## 1. Using Vaulty on Android

### Sign In & Session Restoration
- Tap **Continue with Google** on the login screen to connect your private Google Drive `appData` folder.
- On subsequent launches, Vaulty restores your saved session automatically **without** popping up the Google account picker again.
- No Vaulty backend stores your files — everything lives inside your own Google Drive.

### Adding Documents & Background Upload Queue
1. Tap the **Upload (+)** tab in the bottom navigation bar and choose a source (Camera, Gallery, or Files).
2. Review the optimized image preview right in the form.
   - **Belongs to** defaults automatically to your Google account name (or `Self`).
   - Toggle **Renewal required?** to pick an expiry date and get reminders.
   - The upload date is recorded automatically and displayed subtly in the header.
3. Tap **Add to vault**.
   - Vaulty immediately returns you to the **Documents** tab and queues the upload in the background.
   - Track progress, retries, errors, and multi-file batches via the floating **toast progress bar** above the navigation bar (tap it to open the full queue sheet).
   - If you cancel or go back before tapping **Add to vault**, staged previews are dropped cleanly.

### Browsing, Layouts & Gestures
- **4 Document Layouts**: Under the **Documents** tab, tap the layout icon next to Sort to switch between:
  - **List** (balanced thumbnail + title + renewal status)
  - **Tiles** (wide preview cards)
  - **Grid** (2-column visual gallery)
  - **Compact** (dense single-line rows)
- **Swipe Gestures**:
  - **Swipe right → Share** (green background with share icon)
  - **Swipe left → Move to Trash** (red background with trash icon)
- **Multi-select**: Long-press any document to select multiple items and move them to Trash together.

### Document Detail & Quick Actions
- **Share**: Primary button displays live circular + linear progress (`Fetching…`, `Preparing…`, `Opening…`).
- **Open / Download**: Outlined icon button right beside Share.
- **Edit details**: Pencil icon in the top bar (includes live preview).
- **More (`⋮`) menu**: Contains **Open / download**, **Replace file**, and **Move to Trash**.
- **2-Column Metadata Grid**: Displays `File type`, `Size`, `Uploaded`, `Renewal`, `Belongs to`, and `Renewal date` compactly at a glance.

### Search & Suggestions
- Tap the magnifying glass on **Home** or **Documents** to open instant cached search.
- Shows live suggestions from your titles, owners, tags, file types, and recent/saved searches.
- Tap the sliders icon in the top bar for advanced filters (type, owner, renewal, date range, file size, tags).

### Settings & Cache Storage
Settings are grouped into clear categories:
- **Appearance & Language**: System / Light / Dark theme, English / हिन्दी.
- **Account & Drive**: Connected Google account, Reconnect Drive, storage overview.
- **Security & Reminders**: Biometric lock, expiry lead days, renewal reminders, **Test notification** (automatically requests Android notification permission if not granted yet).
- **Cache & Offline Storage**: Choose maximum cache size (**64 MB – 1 GB**) and clear cached previews/files anytime. Previews persist across app restarts and only re-fetch when a file changes.
- **Data & Vault**: Trash, Export backup, and **Direct Multi-Path Share**.

---

## 2. Cross-OS Multi-Path Direct Share

Direct Share bonds **Wi-Fi LAN + USB** in parallel with adaptive chunk sizing (`256 KB – 8 MB`), zero-wait stream hashing (`~0.1 ms` manifest), crash-safe bitmask resume, and auto-discovery of devices actively waiting to receive.

Open it on Android via: **Settings → Data & vault → Direct Multi-Path Share**.

### Visual Step-by-Step Walkthrough (Verified on Linux ↔ `SM_A217F`)

#### Step 1: Open Direct Multi-Path Share in Settings
Scroll to **Data & vault** and tap **Direct Multi-Path Share**.

![Open Direct Multi-Path Share from Settings](assets/guide_01_settings.png)

#### Step 2: Check Your Device Capabilities & Max Speed
Vaulty automatically detects your device's hardware (`USB 3.0` / `USB 2.0`, CPU cores, Wi-Fi/Ethernet interfaces) and displays your **maximum attainable speed** along with recommended stream count and chunk size.

![Direct Share screen with auto-detected capability card](assets/guide_02_direct_share.png)

#### Step 3: Tap "Start receiving" on the Receiving Device
The device immediately begins listening on port `45789` and broadcasts a live **Ready to receive** beacon so nearby devices discover it automatically.

![Ready to receive files with high-contrast status toast](assets/guide_03_receiving.png)

#### Step 4: Send from Laptop or Phone (Live Multi-Path Result)
Real transfer test from **Linux laptop → `SM_A217F`** over 4 parallel USB links:
- **File**: `laptop_to_phone_10MB.bin` (`10.5 MB`, `10/10` chunks)
- **Time**: **`0.41 s`**
- **Speed**: **`24.2 MB/s`**
- **Retries**: **`0`**

![Completed real transfer from Linux laptop to SM_A217F](assets/guide_04_transfer_done.png)

### Option A: Android ↔ Linux

#### Over Wi-Fi LAN (wireless, zero cables)
1. Make sure **both** your Android phone and Linux PC are connected to the **same Wi-Fi network** (or your phone's mobile hotspot).
   - *Tip:* If your phone shows `192.168.31.x` and Linux shows `10.241.26.x`, they are on different subnets — connect both to the same Wi-Fi or hotspot.
2. On **Linux**, start the desktop receiver:
   ```bash
   # Using the prebuilt binary from GitHub Releases:
   chmod +x vaulty-receiver-linux-x64
   ./vaulty-receiver-linux-x64

   # Or from source:
   cd vaulty
   dart run tool/vaulty_receiver.dart
   ```
   Received files are saved to `~/Downloads/VaultyReceived` (or pass a custom folder path as the first argument).
3. On **Android**, open **Direct Multi-Path Share**:
   - Your Linux PC automatically appears under **Nearby devices** with **Ready to receive**.
   - Tap **Send** → pick any file (small or 1+ GB) and watch it stream in parallel chunks!

#### Over USB Data Cable (`adb reverse` — works even with no Wi-Fi)
1. Connect your Android phone to Linux via USB data cable (enable USB Debugging).
2. Forward the transfer port over USB:
   ```bash
   adb reverse tcp:45789 tcp:45789
   ```
3. Start `./vaulty-receiver-linux-x64` (or `dart run tool/vaulty_receiver.dart`) on Linux.
4. On Android, in **Direct Multi-Path Share**, enter Host IP `127.0.0.1` and Port `45789` (or keep **USB** toggled ON alongside **Wi-Fi** to bond both automatically!).
5. Tap **Send file**.

---

### Option B: Android ↔ Windows

#### Over Wi-Fi LAN
1. Connect both your Android phone and Windows PC to the **same Wi-Fi network** or hotspot.
2. On **Windows**, run the receiver from PowerShell or Command Prompt:
   ```powershell
   # Using the prebuilt binary from GitHub Releases:
   .\vaulty-receiver-windows-x64.exe

   # Or from source:
   cd vaulty
   dart run tool\vaulty_receiver.dart
   ```
   If Windows Defender Firewall prompts, click **Allow** for Private Networks (UDP `45788` for auto-discovery, TCP `45789` for transfer).
   Files are saved to `%USERPROFILE%\Downloads\VaultyReceived`.
3. On **Android**, open **Direct Multi-Path Share** → tap your Windows PC under **Nearby devices** → pick a file and send!

#### Over USB Data Cable (`adb reverse`)
```powershell
adb reverse tcp:45789 tcp:45789
.\vaulty-receiver-windows-x64.exe
```
Then send to `127.0.0.1:45789` on Android (with **USB** enabled).

---

### Option C: Android ↔ Android
1. On **Phone B (Receiver)**, open **Direct Multi-Path Share** and tap **Start receiving**.
2. On **Phone A (Sender)**, open **Direct Multi-Path Share** — Phone B automatically appears at the top as **Ready to receive**.
3. Tap **Send**, select a file, and transfer directly at full Wi-Fi speed.

---

## 3. Maximum-Speed Multi-Channel Sharing (Bonding Wi-Fi + USB Together)

To reach the **highest speed both devices can physically achieve**, enable and connect **every** high-speed medium simultaneously. Vaulty's `DynamicScheduler` automatically measures each link's real-time throughput and RTT, splits chunks across all active links proportionally, and races slow chunks onto faster links (**straggler hedging**).

### Realistic Combined Speed Ceilings

| Your Hardware Combo | Wi-Fi Alone | USB Alone | **Bonded (Wi-Fi + USB Together)** |
| :--- | :---: | :---: | :---: |
| **2.4 GHz Wi-Fi + USB 2.0** | `5–12 MB/s` | `25–35 MB/s` | **`~30–45 MB/s`** |
| **Wi-Fi 5 (5 GHz) + USB 2.0** *(e.g. `SM_A217F`)* | `30–45 MB/s` | `25–35 MB/s` | **`~55–75 MB/s`** *(~1 GB in 14–18s)* |
| **Wi-Fi 6 (5/6 GHz) + USB 3.0/3.2** | `80–150 MB/s` | `200–450 MB/s` | **`~280–550 MB/s`** *(~1 GB in 2–3.5s)* |
| **Gigabit Ethernet (PC) + Wi-Fi 6 + USB 3.2** | `80–150 MB/s` | `200–450 MB/s` | **Maxes out flash storage write speed** |

### Step-by-Step: Bond Wi-Fi + USB Simultaneously

#### 1. Prepare the Fastest Wireless Link (Wi-Fi 5 / Wi-Fi 6)
- Connect both your phone and desktop to the **5 GHz or 6 GHz** band of your router (avoid 2.4 GHz — it is 3–8× slower).
- **No router nearby?** Turn on your phone's **5 GHz Mobile Hotspot** (or **Wi-Fi Direct**), and connect your Linux/Windows laptop to it. You get direct Wi-Fi 5/6 speed with zero router overhead.
- Ensure both devices share the same subnet (e.g. both `192.168.31.x`).

#### 2. Add the Fastest Wired Link (USB 2.0 or USB 3.0)
- Plug in a **data-capable USB cable** (for USB 3.0/3.2 speeds of 200–450 MB/s, use a **USB 3.x cable** plugged into a **blue/SS USB 3.x port** on your PC).
- Forward the transfer port over USB (works on both **Linux** and **Windows**):
  ```bash
  adb reverse tcp:45789 tcp:45789
  ```
  - **Linux**: `CapabilityDetector` automatically checks `/sys/bus/usb/devices/*/speed` (`>= 5000 Mbps`) and upgrades to **USB 3.0 mode** (`6 streams`, `8 MB chunks`).
  - **Alternative (no ADB needed)**: Turn on **USB Tethering** in Android Settings (creates an `rndis0` / `usb0` network interface that Vaulty detects automatically alongside Wi-Fi!).

#### 3. Enable All Available Mediums in Vaulty
1. On **Linux / Windows**, start the receiver:
   ```bash
   ./vaulty-receiver-linux-x64       # Linux
   .\vaulty-receiver-windows-x64.exe # Windows
   ```
   *(On startup, it prints its detected capabilities — e.g. `USB 3.0 + Wi-Fi/LAN bonded · ~6 streams · 8 MB chunks · est. 320 MB/s`.)*
2. On **Android**, open **Settings → Data & vault → Direct Multi-Path Share**.
3. Under **Active mediums**, verify **both** **`Wi-Fi LAN`** and **`USB`** are selected.
4. Check the top **Your max speed** card and the peer's **Max: ~X MB/s** line — Vaulty automatically picks the fastest shared capability between both devices.
5. Tap **Send** on the discovered **Ready to receive** desktop card (Vaulty opens parallel Wi-Fi streams **and** automatically adds the `127.0.0.1:45789` USB link at the same time!).

### Other Mediums & Their Best Role
- **Ethernet (desktop) + Wi-Fi (phone)**: Best wireless pairing when your PC has a wired LAN port — eliminates Wi-Fi airtime contention.
- **Internet / Relay *(Phase 3)***: Off-LAN fallback when devices are in different locations; can also add mobile data (4G/5G) throughput if bonded independently.
- **Bluetooth *(fallback only)***: Caps at **~0.2–2 MB/s**, so Vaulty intentionally keeps it out of bulk chunk transfers and reserves it for discovery, pairing, and tiny-file fallback when no Wi-Fi or USB is available.

### Quick Max-Speed Checklist
- [ ] Phone & PC on **5 GHz / 6 GHz Wi-Fi** (or direct hotspot) — same subnet
- [ ] **USB data cable** plugged into a **USB 3.0 (blue/SS)** port if supported
- [ ] `adb reverse tcp:45789 tcp:45789` active (or **USB Tethering** enabled)
- [ ] Both **`Wi-Fi LAN`** and **`USB`** toggled **ON** in Direct Share
- [ ] Keep screen on / app foregrounded during multi-GB transfers so Android doesn't throttle sockets

---

## 4. Troubleshooting & Tips

| Issue | Solution |
| :--- | :--- |
| **Desktop doesn't appear under Nearby devices** | Check both devices are on the exact same Wi-Fi subnet (not guest Wi-Fi with AP isolation). Allow UDP `45788` and TCP `45789` in your firewall, or type the desktop's IP manually in **Connect by IP / USB tunnel**. |
| **USB transfer doesn't connect** | Verify `adb devices` shows your phone, then run `adb reverse tcp:45789 tcp:45789`. Make sure **USB** is toggled on in Direct Share. |
| **Lower speed than expected** | Use **5 GHz Wi-Fi** instead of 2.4 GHz, and bond **Wi-Fi + USB** together for maximum speed. On newer USB 3.0 devices, `CapabilityDetector` automatically recommends higher stream counts and `8 MB` chunks. |
| **Notifications test button asks for permission** | Tap **Test notification** once to trigger the Android notification prompt, grant permission, and it will immediately deliver the test notification. |
| **Rebuilding the Windows GUI app locally** | Copy `vaulty/desktop_templates/windows` to `vaulty/windows` on a filesystem that supports symlinks (Windows NTFS or Linux ext4), then run `flutter build windows --release`. |

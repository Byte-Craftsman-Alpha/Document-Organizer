package app.vaulty.vaulty

import android.Manifest
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import java.io.ByteArrayOutputStream
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri
import android.net.wifi.WifiManager
import android.net.wifi.WifiNetworkSpecifier
import android.net.wifi.p2p.WifiP2pConfig
import android.net.wifi.p2p.WifiP2pGroup
import android.net.wifi.p2p.WifiP2pManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Parcelable
import android.provider.OpenableColumns
import android.provider.Settings
import android.webkit.MimeTypeMap
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.KeyStore
import java.util.UUID
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.CipherInputStream
import javax.crypto.CipherOutputStream
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONArray
import org.json.JSONObject

class MainActivity : FlutterFragmentActivity() {
    private var channel: MethodChannel? = null
    private var renewalChannel: MethodChannel? = null
    private var apChannel: MethodChannel? = null
    private var hotspotReservation: WifiManager.LocalOnlyHotspotReservation? = null
    private var p2pManager: WifiP2pManager? = null
    private var p2pChannel: WifiP2pManager.Channel? = null
    private var p2pGroupActive = false
    private var apNetworkCallback: ConnectivityManager.NetworkCallback? = null
    private var apBoundNetwork: Network? = null
    private var pendingApResult: MethodChannel.Result? = null
    private var pendingPickResult: MethodChannel.Result? = null
    private var lastP2pFailureReason: Int? = null
    private val wifiPermRequestCode = 45789
    private val pickFileRequestCode = 45790
    private var openRenewals = false
    private val worker = Executors.newSingleThreadExecutor()
    private val root get() = File(filesDir, "incoming-encrypted").apply { mkdirs() }
    private val maximum = 50L * 1024 * 1024
    private val batchMaximum = 500L * 1024 * 1024
    private var pendingChangedNotification = false
    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val alias = "vaulty-incoming-v1"
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256).build())
        }.generateKey()
    }
    private fun encrypt(file: File, write: (java.io.OutputStream) -> Unit) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, key()) }
        file.outputStream().use { raw -> raw.write(cipher.iv); CipherOutputStream(raw,cipher).use(write) }
    }
    private fun decrypt(file: File): ByteArray = file.inputStream().use { raw ->
        val iv = ByteArray(12)
        check(raw.read(iv) == 12)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.DECRYPT_MODE,key(),GCMParameterSpec(128,iv)) }
        CipherInputStream(raw,cipher).use { it.readBytes() }
    }
    private fun load(): MutableList<JSONObject> {
        val file = File(root,"manifest.bin")
        val rows = if (!file.exists()) JSONArray() else try { JSONArray(String(decrypt(file),Charsets.UTF_8)) } catch (_: Exception) { JSONArray() }
        val result = mutableListOf<JSONObject>()
        for (i in 0 until rows.length()) {
            val row = rows.getJSONObject(i)
            if (System.currentTimeMillis() - row.optLong("created") < 24L*60*60*1000) result.add(row)
            else File(root,row.getString("id")+".bin").delete()
        }
        val active = result.map { it.getString("id")+".bin" }.toSet()
        root.listFiles()?.filter { it.name!="manifest.bin" && it.name !in active && System.currentTimeMillis()-it.lastModified()>24L*60*60*1000 }?.forEach { it.delete() }
        return result
    }
    private fun save(rows: List<JSONObject>) {
        val tmp = File(root,"manifest.tmp")
        encrypt(tmp) { it.write(JSONArray(rows).toString().toByteArray(Charsets.UTF_8)) }
        check(tmp.renameTo(File(root,"manifest.bin")))
    }
    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        apChannel = MethodChannel(engine.dartExecutor.binaryMessenger, "app.vaulty/ap").also { bridge ->
            bridge.setMethodCallHandler { call, result ->
                when (call.method) {
                    "startAp" -> startLocalHotspot(result)
                    "pickFileFast" -> launchFastFilePicker(result)
                    "detectHardware" -> result.success(detectHardwareCaps())
                    "updateTransferNotif" -> {
                        TransferForegroundService.update(
                            applicationContext,
                            call.argument<String>("title") ?: "Direct Share",
                            call.argument<String>("text") ?: "Transferring…",
                            call.argument<Int>("progress") ?: 0,
                            call.argument<Boolean>("indeterminate") ?: true,
                        )
                        result.success(null)
                    }
                    "finishTransferNotif" -> {
                        TransferForegroundService.finish(
                            applicationContext,
                            call.argument<String>("title") ?: "Direct Share",
                            call.argument<String>("text") ?: "Transfer finished",
                        )
                        result.success(null)
                    }
                    "clearTransferNotif" -> {
                        TransferForegroundService.clear(applicationContext)
                        result.success(null)
                    }
                    "stopAp" -> {
                        stopLocalHotspot()
                        result.success(null)
                    }
                    "disconnectAp" -> {
                        disconnectFromTempAp()
                        result.success(null)
                    }
                    "connectAp" -> {
                        val ssid = call.argument<String>("ssid") ?: ""
                        val pwd = call.argument<String>("password") ?: ""
                        connectToTempAp(ssid, pwd, result)
                    }
                    "openSettings" -> {
                        val kind = call.argument<String>("kind") ?: "wifi"
                        val intent = when (kind) {
                            "hotspot" -> Intent(Settings.ACTION_WIRELESS_SETTINGS)
                            "permissions" -> Intent(
                                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                Uri.parse("package:$packageName")
                            )
                            else -> Intent(Settings.ACTION_WIFI_SETTINGS)
                        }
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        try {
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
        renewalChannel=MethodChannel(engine.dartExecutor.binaryMessenger,"app.vaulty/renewals").also { bridge ->
            bridge.setMethodCallHandler { call,result ->
                if(call.method=="takeOpen") {val open=openRenewals;openRenewals=false;result.success(open)}
                else if(call.method=="deviceName") {result.success(android.os.Build.MODEL ?: "Android")}
                else worker.execute {
                    try {
                        val value:Any?=when(call.method) {
                            "update" -> {Renewals.update(applicationContext,call.arguments as Map<*,*>);null}
                            "clear" -> {Renewals.clear(applicationContext);null}
                            "language" -> {Renewals.language(applicationContext,call.argument<String>("language") ?: "en");null}
                            "test" -> {Renewals.test(applicationContext,call.argument<String>("language") ?: "en");null}
                            "status" -> Renewals.status(applicationContext)
                            "check" -> {Renewals.check(applicationContext);null}
                            else -> error("Unknown reminder operation")
                        }
                        runOnUiThread {result.success(value)}
                    } catch(e:Exception) {runOnUiThread {result.error("renewals",e.message ?: "Could not update reminders",null)}}
                }
            }
        }
        channel = MethodChannel(engine.dartExecutor.binaryMessenger,"app.vaulty/incoming").also { channel ->
            channel.setMethodCallHandler { call, result ->
                worker.execute {
                    try {
                        val rows = load()
                        val id = call.argument<String>("id")
                        val value: Any? = when(call.method) {
                            "downscaleImage" -> {
                                val bytes = call.argument<ByteArray>("bytes") ?: error("No image supplied")
                                val maxDim = (call.argument<Int>("maxDim") ?: 480).coerceIn(128, 1280)
                                val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                                BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
                                var sample = 1
                                val longest = maxOf(bounds.outWidth, bounds.outHeight)
                                while (longest / (sample * 2) >= maxDim) sample *= 2
                                val decodeOpts = BitmapFactory.Options().apply {
                                    inSampleSize = sample
                                    inPreferredConfig = Bitmap.Config.RGB_565
                                }
                                val decoded = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, decodeOpts)
                                    ?: error("Could not decode image")
                                try {
                                    val w = decoded.width
                                    val h = decoded.height
                                    val scale = minOf(1.0f, maxDim.toFloat() / maxOf(w, h).coerceAtLeast(1))
                                    val target = if (scale < 0.99f) {
                                        Bitmap.createScaledBitmap(decoded, (w * scale).toInt().coerceAtLeast(1), (h * scale).toInt().coerceAtLeast(1), true)
                                    } else decoded
                                    try {
                                        ByteArrayOutputStream().use { out ->
                                            target.compress(Bitmap.CompressFormat.JPEG, 80, out)
                                            out.toByteArray()
                                        }
                                    } finally {
                                        if (target !== decoded) target.recycle()
                                    }
                                } finally {
                                    decoded.recycle()
                                }
                            }
                            "renderPdf" -> {
                                val bytes = call.argument<ByteArray>("bytes") ?: error("No PDF supplied")
                                check(bytes.size <= maximum)
                                val temp = File.createTempFile("vaulty-preview-", ".pdf", cacheDir)
                                try {
                                    temp.writeBytes(bytes)
                                    PdfRenderer(ParcelFileDescriptor.open(temp,ParcelFileDescriptor.MODE_READ_ONLY)).use { pdf ->
                                        check(pdf.pageCount > 0)
                                        pdf.openPage(0).use { page ->
                                            val scale = minOf(1200.0/page.width,1600.0/page.height)
                                            val bitmap=Bitmap.createBitmap((page.width*scale).toInt().coerceAtLeast(1),(page.height*scale).toInt().coerceAtLeast(1),Bitmap.Config.ARGB_8888)
                                            try {
                                                bitmap.eraseColor(android.graphics.Color.WHITE)
                                                page.render(bitmap,null,null,PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                                                ByteArrayOutputStream().use { out -> bitmap.compress(Bitmap.CompressFormat.PNG,100,out);out.toByteArray() }
                                            } finally { bitmap.recycle() }
                                        }
                                    }
                                } finally { temp.delete() }
                            }
                            "pending" -> rows.map { row -> mapOf("id" to row.getString("id"),"name" to row.getString("name"),"size" to row.optLong("size"),"mime" to row.optString("mime"),"error" to row.optString("error"),"kind" to row.optString("kind")) }
                            "read" -> {
                                val row = rows.firstOrNull { it.getString("id")==id } ?: error("This import expired. Share it into Vaulty again.")
                                check(row.optString("error").isEmpty()) { row.optString("error") }
                                val file = File(root,row.getString("id")+".bin")
                                check(file.length() <= maximum+64) { "File exceeds 50 MB." }
                                decrypt(file)
                            }
                            "discard" -> { rows.removeAll { it.getString("id")==id }; if (id != null && Regex("[a-f0-9-]{36}").matches(id)) File(root,"$id.bin").delete(); save(rows); null }
                            "clear" -> { root.deleteRecursively(); cacheDir.listFiles()?.filter { it.name.startsWith("vaulty-preview-") }?.forEach { it.delete() }; null }
                            else -> error("Unknown import operation")
                        }
                        runOnUiThread { result.success(value) }
                    } catch (e: Exception) { runOnUiThread { result.error("import",e.message ?: "Could not read shared files",null) } }
                }
            }
        }
        if (pendingChangedNotification) {
            pendingChangedNotification = false
            runOnUiThread { channel?.invokeMethod("changed", null) }
        }
    }
    override fun onCreate(state: Bundle?) { super.onCreate(state); receiveRenewal(intent); receive(intent) }
    override fun onNewIntent(intent: Intent) { super.onNewIntent(intent); setIntent(intent); receiveRenewal(intent); receive(intent) }
    private fun receiveRenewal(intent:Intent?) {
        if(intent?.getBooleanExtra("vaulty_open_home",false)==true) {
            openRenewals=true;intent.removeExtra("vaulty_open_home");renewalChannel?.invokeMethod("openHome",null)
        }
    }
    private fun addParsedUri(raw: String?, list: MutableList<Uri>) {
        if (raw.isNullOrBlank()) return
        if (raw.contains(",file:") || raw.contains(",content:") || raw.contains("\n") || raw.contains(",")) {
            raw.split(Regex("[,\\n]+")).forEach { addParsedUri(it.trim(), list) }
            return
        }
        try {
            val parsed = Uri.parse(raw.trim())
            if (parsed != null && (parsed.scheme == "file" || parsed.scheme == "content")) {
                list.add(parsed)
            }
        } catch (_: Exception) {}
    }

    private fun addUri(uri: Uri?, list: MutableList<Uri>) {
        if (uri == null) return
        val str = uri.toString()
        if (str.contains(",file:") || str.contains(",content:") || str.contains(",")) {
            addParsedUri(str, list)
        } else {
            list.add(uri)
        }
    }

    private fun extractUris(intent: Intent): List<Uri> {
        val result = mutableListOf<Uri>()
        intent.clipData?.let { clip ->
            for (i in 0 until clip.itemCount) {
                val item = clip.getItemAt(i)
                item.uri?.let { addUri(it, result) }
                if (item.uri == null && item.text != null) {
                    addParsedUri(item.text.toString(), result)
                }
            }
        }
        intent.data?.let { addUri(it, result) }
        val extras = intent.extras
        if (extras != null) {
            val stream = extras.get(Intent.EXTRA_STREAM)
            when (stream) {
                is Uri -> addUri(stream, result)
                is Collection<*> -> {
                    for (item in stream) {
                        when (item) {
                            is Uri -> addUri(item, result)
                            is String -> addParsedUri(item, result)
                            is Parcelable -> if (item is Uri) addUri(item, result)
                        }
                    }
                }
                is Array<*> -> {
                    for (item in stream) {
                        when (item) {
                            is Uri -> addUri(item, result)
                            is String -> addParsedUri(item, result)
                            is Parcelable -> if (item is Uri) addUri(item, result)
                        }
                    }
                }
                is String -> addParsedUri(stream, result)
                is Parcelable -> if (stream is Uri) addUri(stream, result)
            }
        }
        return result.distinct()
    }

    private fun detectKind(bytes: ByteArray, len: Int): String? {
        if (len >= 5 && bytes[0] == '%'.code.toByte() && bytes[1] == 'P'.code.toByte() && bytes[2] == 'D'.code.toByte() && bytes[3] == 'F'.code.toByte() && bytes[4] == '-'.code.toByte()) return "pdf"
        if (len >= 3 && bytes[0] == 0xFF.toByte() && bytes[1] == 0xD8.toByte() && bytes[2] == 0xFF.toByte()) return "jpg"
        if (len >= 8 && bytes[0] == 0x89.toByte() && bytes[1] == 0x50.toByte() && bytes[2] == 0x4E.toByte() && bytes[3] == 0x47.toByte() && bytes[4] == 0x0D.toByte() && bytes[5] == 0x0A.toByte() && bytes[6] == 0x1A.toByte() && bytes[7] == 0x0A.toByte()) return "png"
        if (len >= 12 && bytes[0] == 'R'.code.toByte() && bytes[1] == 'I'.code.toByte() && bytes[2] == 'F'.code.toByte() && bytes[3] == 'F'.code.toByte() && bytes[8] == 'W'.code.toByte() && bytes[9] == 'E'.code.toByte() && bytes[10] == 'B'.code.toByte() && bytes[11] == 'P'.code.toByte()) return "webp"
        if (len >= 6 && (String(bytes, 0, 6, Charsets.US_ASCII) == "GIF87a" || String(bytes, 0, 6, Charsets.US_ASCII) == "GIF89a")) return "gif"
        if (len >= 12 && String(bytes, 4, 4, Charsets.US_ASCII) == "ftyp") {
            val brand = String(bytes, 8, 4, Charsets.US_ASCII)
            if (brand in listOf("heic", "heix", "hevc", "hevx", "mif1", "msf1")) return "heic"
        }
        if (len >= 4 && bytes[0] == 0x50.toByte() && bytes[1] == 0x4B.toByte() && bytes[2] == 0x03.toByte() && bytes[3] == 0x04.toByte()) return "docx"
        return null
    }

    private fun kindFromExtension(name: String): String? {
        val ext = name.substringAfterLast('.', "").lowercase()
        return when (ext) {
            "pdf" -> "pdf"
            "jpg", "jpeg" -> "jpg"
            "png" -> "png"
            "webp" -> "webp"
            "gif" -> "gif"
            "heic", "heif" -> "heic"
            "docx" -> "docx"
            else -> null
        }
    }

    @Suppress("DEPRECATION")
    private fun receive(shared: Intent?) {
        if (shared == null || (shared.action != Intent.ACTION_SEND && shared.action != Intent.ACTION_SEND_MULTIPLE)) return
        val uris = try {
            extractUris(shared)
        } catch (_: Exception) {
            emptyList()
        }
        shared.action = null // Do not duplicate this intent on activity recreation.
        worker.execute {
            val rows = load()
            val incoming = uris.distinct()
            if (incoming.isEmpty()) rows.add(JSONObject().put("id", UUID.randomUUID().toString()).put("name", "No document attached").put("created", System.currentTimeMillis()).put("error", "Share a file attachment, not just text or a link."))
            var total = rows.sumOf { it.optLong("size") }
            val available = (20 - rows.size).coerceAtLeast(0)
            for (uri in incoming.take(available)) {
                val id = UUID.randomUUID().toString()
                val row = JSONObject().put("id", id).put("name", "Shared document").put("created", System.currentTimeMillis())
                val file = File(root, "$id.bin")
                try {
                    check(uri.scheme == "content" || uri.scheme == "file") { "This app did not provide a readable content attachment. Save it to Files and share again." }
                    var name: String? = null
                    var size: Long = -1L
                    var mime: String? = null

                    if (uri.scheme == "file") {
                        val f = File(uri.path ?: "")
                        if (f.exists()) {
                            name = f.name
                            size = f.length()
                        }
                    } else {
                        try {
                            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { cursor ->
                                if (cursor.moveToFirst()) {
                                    val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                                    if (nameIdx >= 0 && !cursor.isNull(nameIdx)) name = cursor.getString(nameIdx).take(240)
                                    val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                                    if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) size = cursor.getLong(sizeIdx)
                                }
                            }
                        } catch (_: Exception) {}
                    }
                    val finalName = if (name.isNullOrBlank()) {
                        uri.lastPathSegment?.take(240)?.ifBlank { null } ?: "Shared document"
                    } else {
                        name!!
                    }
                    row.put("name", finalName)
                    if (size > maximum) {
                        error("Choose a file up to 50 MB.")
                    }

                    try {
                        mime = contentResolver.getType(uri)
                    } catch (_: Exception) {}
                    if (mime.isNullOrBlank() || mime == "*/*") {
                        val ext = finalName.substringAfterLast('.', "")
                        if (ext.isNotEmpty()) {
                            mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext.lowercase())
                        }
                    }
                    row.put("mime", mime ?: shared.type ?: "application/octet-stream")

                    val input = if (uri.scheme == "file") {
                        val f = File(uri.path ?: "")
                        if (f.exists()) f.inputStream() else contentResolver.openInputStream(uri)
                    } else {
                        contentResolver.openInputStream(uri)
                    } ?: error("The sending app did not allow access to this file.")

                    var count = 0L
                    var detectedKind: String? = null
                    input.use { stream ->
                        encrypt(file) { output ->
                            val buffer = ByteArray(64 * 1024)
                            while (true) {
                                val read = stream.read(buffer)
                                if (read < 0) break
                                if (count == 0L) {
                                    detectedKind = detectKind(buffer, read)
                                }
                                count += read
                                check(count <= maximum && total + count <= batchMaximum) { "Limit: 50 MB per file and 500 MB per pending batch." }
                                output.write(buffer, 0, read)
                            }
                        }
                    }
                    check(count > 0) { "Empty file." }
                    row.put("size", count)
                    total += count
                    if (detectedKind == null) {
                        detectedKind = kindFromExtension(finalName)
                    }
                    if (detectedKind != null) {
                        row.put("kind", detectedKind)
                    }
                } catch (e: Exception) {
                    file.delete()
                    row.put("size", 0).put("error", e.message ?: "Could not read attachment.")
                }
                rows.add(row)
            }
            if (incoming.size > available && rows.none { it.optString("name") == "Additional files not imported" }) {
                rows.add(JSONObject().put("id", UUID.randomUUID().toString()).put("name", "Additional files not imported").put("created", System.currentTimeMillis()).put("error", "At most 20 pending files are allowed. Finish or discard this batch, then share the remaining originals again."))
            }
            try {
                save(rows)
                if (channel != null) {
                    runOnUiThread { channel?.invokeMethod("changed", null) }
                } else {
                    pendingChangedNotification = true
                }
            } catch (_: Exception) {}
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == wifiPermRequestCode) {
            val cb = pendingApResult
            pendingApResult = null
            if (cb == null) return
            val granted = grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }
            if (granted) {
                startLocalHotspot(cb)
            } else {
                cb.success(
                    mapOf(
                        "ok" to false,
                        "code" to "PERMISSION_DENIED",
                        "message" to "Allow Nearby Wi-Fi / Location permission in Settings to create a temporary AP."
                    )
                )
            }
        }
    }

    override fun onDestroy() {
        stopLocalHotspot()
        super.onDestroy()
    }

    private fun detectHardwareCaps(): Map<String, Any?> {
        var wifiStandard = "Wi-Fi"
        var wifiFreqMhz = 0
        var wifiLinkMbps = 0
        try {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            @Suppress("DEPRECATION")
            val info = wm.connectionInfo
            if (info != null) {
                wifiFreqMhz = info.frequency
                wifiLinkMbps = info.linkSpeed
                wifiStandard = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    when (info.wifiStandard) {
                        7 -> "Wi-Fi 7"
                        6 -> "Wi-Fi 6"
                        5 -> "Wi-Fi 5"
                        4 -> "Wi-Fi 4"
                        else -> if (wifiFreqMhz >= 5000) "Wi-Fi 5" else "Wi-Fi 4"
                    }
                } else {
                    if (wifiFreqMhz >= 5000) "Wi-Fi 5" else "Wi-Fi 4"
                }
            }
        } catch (_: Exception) {}

        var usbVersion = "USB 2.0"
        var usbSpeedMbps = 480
        try {
            val udcDir = File("/sys/class/udc")
            if (udcDir.exists() && udcDir.isDirectory) {
                udcDir.listFiles()?.forEach { node ->
                    val speedFile = File(node, "current_speed")
                    if (speedFile.exists() && speedFile.canRead()) {
                        val raw = speedFile.readText().trim().lowercase()
                        when {
                            raw.contains("super-speed-plus") -> {
                                usbVersion = "USB 3.2"
                                usbSpeedMbps = 10000
                            }
                            raw.contains("super-speed") -> {
                                usbVersion = "USB 3.0"
                                usbSpeedMbps = 5000
                            }
                            raw.contains("high-speed") -> {
                                usbVersion = "USB 2.0"
                                usbSpeedMbps = 480
                            }
                            raw.contains("full-speed") -> {
                                usbVersion = "USB 1.1"
                                usbSpeedMbps = 12
                            }
                        }
                    }
                }
            }
        } catch (_: Exception) {}

        var wifiDirectSupported = false
        var wifiAwareSupported = false
        var wifi5GhzSupported = false
        var totalRamMb = 0L
        try {
            wifiDirectSupported = packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_DIRECT)
            wifiAwareSupported = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_AWARE)
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            wifi5GhzSupported = wm.is5GHzBandSupported
        } catch (_: Exception) {}
        try {
            val am = applicationContext.getSystemService(Context.ACTIVITY_SERVICE) as android.app.ActivityManager
            val mi = android.app.ActivityManager.MemoryInfo()
            am.getMemoryInfo(mi)
            totalRamMb = mi.totalMem / (1024L * 1024L)
        } catch (_: Exception) {}

        return mapOf(
            "wifiStandard" to wifiStandard,
            "wifiFreqMhz" to wifiFreqMhz,
            "wifiLinkMbps" to wifiLinkMbps,
            "usbVersion" to usbVersion,
            "usbSpeedMbps" to usbSpeedMbps,
            "wifiDirectSupported" to wifiDirectSupported,
            "wifiAwareSupported" to wifiAwareSupported,
            "wifi5GhzSupported" to wifi5GhzSupported,
            "totalRamMb" to totalRamMb,
        )
    }

    private fun findInterfaceIpv4(ifName: String?): String? {
        if (ifName.isNullOrBlank()) return null
        return try {
            val ni = java.net.NetworkInterface.getByName(ifName) ?: return null
            ni.inetAddresses.toList()
                .firstOrNull { it is java.net.Inet4Address && !it.isLoopbackAddress }
                ?.hostAddress
        } catch (_: Exception) {
            null
        }
    }

    private fun findApInterfaceIpv4(): String? {
        for (candidate in listOf("swlan0", "ap0", "wlan1", "wlan2", "softap0")) {
            findInterfaceIpv4(candidate)?.let { return it }
        }
        return try {
            java.net.NetworkInterface.getNetworkInterfaces()?.toList()
                ?.firstOrNull { ni ->
                    val n = ni.name.lowercase()
                    n.startsWith("p2p") || n.startsWith("ap") || n.startsWith("swlan") || n.contains("softap")
                }
                ?.inetAddresses?.toList()
                ?.firstOrNull { it is java.net.Inet4Address && !it.isLoopbackAddress }
                ?.hostAddress
        } catch (_: Exception) {
            null
        }
    }

    private fun disconnectFromTempAp() {
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            cm.bindProcessToNetwork(null)
            apNetworkCallback?.let { cm.unregisterNetworkCallback(it) }
        } catch (_: Exception) {}
        apNetworkCallback = null
        apBoundNetwork = null
    }

    private fun stopLocalHotspot() {
        if (p2pGroupActive) {
            p2pGroupActive = false
            try {
                val mgr = p2pManager
                val ch = p2pChannel
                if (mgr != null && ch != null) {
                    mgr.removeGroup(ch, null)
                }
            } catch (_: Exception) {}
        }
        try {
            hotspotReservation?.close()
        } catch (_: Exception) {}
        hotspotReservation = null
        disconnectFromTempAp()
    }

    private fun requiredApPermission(): String =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.NEARBY_WIFI_DEVICES
        } else {
            Manifest.permission.ACCESS_FINE_LOCATION
        }

    private fun startWifiDirectGroup(
        prefer5Ghz: Boolean,
        onReady: (Map<String, Any?>) -> Unit,
        onFallback: () -> Unit,
        retryIfBusy: Boolean = true,
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
            !packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_DIRECT)
        ) {
            onFallback()
            return
        }
        var settled = false
        val mainHandler = Handler(Looper.getMainLooper())
        val timeoutTask = Runnable {
            if (!settled) {
                settled = true
                lastP2pFailureReason = -1
                try {
                    p2pManager?.let { m -> p2pChannel?.let { c -> m.removeGroup(c, null) } }
                } catch (_: Exception) {}
                mainHandler.postDelayed({ onFallback() }, 400L)
            }
        }
        mainHandler.postDelayed(timeoutTask, 4500L)
        try {
            val mgr = p2pManager
                ?: (applicationContext.getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager)
                    ?.also { p2pManager = it }
            if (mgr == null) {
                mainHandler.removeCallbacks(timeoutTask)
                onFallback()
                return
            }
            val ch = p2pChannel ?: mgr.initialize(applicationContext, Looper.getMainLooper(), null)
                ?.also { p2pChannel = it }
            if (ch == null) {
                mainHandler.removeCallbacks(timeoutTask)
                onFallback()
                return
            }
            val suffix = UUID.randomUUID().toString().replace("-", "").take(4).uppercase()
            val pass = UUID.randomUUID().toString().replace("-", "").take(12)
            val cfg = WifiP2pConfig.Builder()
                .setNetworkName("DIRECT-VL-$suffix")
                .setPassphrase(pass)
                .setGroupOperatingBand(
                    if (prefer5Ghz) {
                        WifiP2pConfig.GROUP_OWNER_BAND_5GHZ
                    } else {
                        WifiP2pConfig.GROUP_OWNER_BAND_AUTO
                    }
                )
                .build()
            mgr.createGroup(ch, cfg, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
                    // Wait briefly for kernel to bring up p2p interface & assign 192.168.49.1.
                    mainHandler.postDelayed({
                        try {
                            mgr.requestGroupInfo(ch) { group: WifiP2pGroup? ->
                                if (settled) return@requestGroupInfo
                                if (group != null && !group.networkName.isNullOrBlank()) {
                                    settled = true
                                    mainHandler.removeCallbacks(timeoutTask)
                                    p2pGroupActive = true
                                    val hostIp = findInterfaceIpv4(group.`interface`) ?: "192.168.49.1"
                                    val bandLabel = if (prefer5Ghz) "5 GHz" else "Auto"
                                    runOnUiThread {
                                        onReady(
                                            mapOf(
                                                "ok" to true,
                                                "mode" to "p2p",
                                                "band" to bandLabel,
                                                "ssid" to group.networkName,
                                                "password" to (group.passphrase ?: pass),
                                                "host" to hostIp,
                                            )
                                        )
                                    }
                                } else {
                                    settled = true
                                    mainHandler.removeCallbacks(timeoutTask)
                                    onFallback()
                                }
                            }
                        } catch (_: Exception) {
                            if (!settled) {
                                settled = true
                                mainHandler.removeCallbacks(timeoutTask)
                                onFallback()
                            }
                        }
                    }, 350L)
                }

                override fun onFailure(reason: Int) {
                    if (!settled) {
                        settled = true
                        mainHandler.removeCallbacks(timeoutTask)
                        lastP2pFailureReason = reason
                        try {
                            mgr.removeGroup(ch, null)
                        } catch (_: Exception) {}
                        if (reason == WifiP2pManager.BUSY && retryIfBusy) {
                            // Clear any stale P2P group from a previous process and retry once.
                            mainHandler.postDelayed({
                                startWifiDirectGroup(
                                    prefer5Ghz = prefer5Ghz,
                                    onReady = onReady,
                                    onFallback = onFallback,
                                    retryIfBusy = false,
                                )
                            }, 450L)
                        } else {
                            // Wait briefly so the Wi-Fi HAL releases the P2P interface before LocalOnlyHotspot starts.
                            mainHandler.postDelayed({ onFallback() }, 400L)
                        }
                    }
                }
            })
        } catch (_: Exception) {
            if (!settled) {
                settled = true
                mainHandler.removeCallbacks(timeoutTask)
                onFallback()
            }
        }
    }

    private fun startLocalHotspot(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            result.success(mapOf("ok" to false, "code" to "UNSUPPORTED", "message" to "Temporary AP requires Android 8.0 or newer."))
            return
        }
        val perm = requiredApPermission()
        if (ContextCompat.checkSelfPermission(this, perm) != PackageManager.PERMISSION_GRANTED) {
            pendingApResult = result
            ActivityCompat.requestPermissions(this, arrayOf(perm), wifiPermRequestCode)
            return
        }
        // Prefer 5 GHz Wi-Fi Direct P2P group (Android 10+) for up to 5-10x faster phone-to-phone
        // wireless speed; fall back seamlessly to LocalOnlyHotspot if P2P is busy or unsupported.
        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        // Always probe WifiP2pService first (even if p2pGroupActive reset across app restart):
        // Android keeps DIRECT-VL-* groups alive after process death, which otherwise makes
        // createGroup() return BUSY (code 2) and LocalOnlyHotspot fail with ERROR_GENERIC (code 2).
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
            packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_DIRECT)
        ) {
            try {
                val mgr = p2pManager
                    ?: (applicationContext.getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager)
                        ?.also { p2pManager = it }
                val ch = if (mgr != null) {
                    p2pChannel ?: mgr.initialize(applicationContext, Looper.getMainLooper(), null)
                        ?.also { p2pChannel = it }
                } else {
                    null
                }
                if (mgr != null && ch != null) {
                    mgr.requestGroupInfo(ch) { group ->
                        val name = group?.networkName
                        val pass = group?.passphrase
                        if (group != null && !name.isNullOrBlank() &&
                            name.startsWith("DIRECT-VL-") && !pass.isNullOrEmpty()
                        ) {
                            p2pGroupActive = true
                            val hostIp = findInterfaceIpv4(group.`interface`) ?: "192.168.49.1"
                            runOnUiThread {
                                result.success(
                                    mapOf(
                                        "ok" to true,
                                        "mode" to "p2p",
                                        "band" to (if (wm.is5GHzBandSupported) "5 GHz" else "Auto"),
                                        "ssid" to name,
                                        "password" to pass,
                                        "host" to hostIp,
                                    )
                                )
                            }
                        } else if (group != null && name?.startsWith("DIRECT-VL-") == true) {
                            // Stale Vaulty group without passphrase — remove and recreate cleanly.
                            try {
                                mgr.removeGroup(ch, null)
                            } catch (_: Exception) {}
                            Handler(Looper.getMainLooper()).postDelayed({
                                startWifiDirectGroup(
                                    prefer5Ghz = wm.is5GHzBandSupported,
                                    onReady = { info -> result.success(info) },
                                    onFallback = { startLocalOnlyHotspotFallback(wm, result) },
                                )
                            }, 400L)
                        } else {
                            p2pGroupActive = false
                            startWifiDirectGroup(
                                prefer5Ghz = wm.is5GHzBandSupported,
                                onReady = { info -> result.success(info) },
                                onFallback = { startLocalOnlyHotspotFallback(wm, result) },
                            )
                        }
                    }
                    return
                }
            } catch (_: Exception) {
                p2pGroupActive = false
            }
        }
        startWifiDirectGroup(
            prefer5Ghz = wm.is5GHzBandSupported,
            onReady = { info -> result.success(info) },
            onFallback = { startLocalOnlyHotspotFallback(wm, result) },
        )
    }

    private fun startLocalOnlyHotspotFallback(wm: WifiManager, result: MethodChannel.Result) {
        try {
            hotspotReservation?.let { res ->
                val ssid = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    res.softApConfiguration.ssid ?: "Vaulty-Direct"
                } else {
                    @Suppress("DEPRECATION")
                    res.wifiConfiguration?.SSID?.trim('"') ?: "Vaulty-Direct"
                }
                val pwd = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    res.softApConfiguration.passphrase ?: ""
                } else {
                    @Suppress("DEPRECATION")
                    res.wifiConfiguration?.preSharedKey?.trim('"') ?: ""
                }
                result.success(mapOf("ok" to true, "mode" to "ap", "band" to "Auto", "ssid" to ssid, "password" to pwd))
                return
            }
            wm.startLocalOnlyHotspot(
                object : WifiManager.LocalOnlyHotspotCallback() {
                    override fun onStarted(reservation: WifiManager.LocalOnlyHotspotReservation) {
                        hotspotReservation = reservation
                        val ssid = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            reservation.softApConfiguration.ssid ?: "Vaulty-Direct"
                        } else {
                            @Suppress("DEPRECATION")
                            reservation.wifiConfiguration?.SSID?.trim('"') ?: "Vaulty-Direct"
                        }
                        val pwd = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            reservation.softApConfiguration.passphrase ?: ""
                        } else {
                            @Suppress("DEPRECATION")
                            reservation.wifiConfiguration?.preSharedKey?.trim('"') ?: ""
                        }
                        val hostIp = findApInterfaceIpv4()
                        runOnUiThread {
                            result.success(
                                buildMap<String, Any?> {
                                    put("ok", true)
                                    put("mode", "ap")
                                    put("band", "Auto")
                                    put("ssid", ssid)
                                    put("password", pwd)
                                    if (hostIp != null) put("host", hostIp)
                                }
                            )
                        }
                    }

                    override fun onFailed(reason: Int) {
                        val p2pNote = lastP2pFailureReason?.let { " (P2P code $it)" } ?: ""
                        lastP2pFailureReason = null
                        val (code, msg) = when (reason) {
                            ERROR_TETHERING_DISALLOWED -> "CONFLICT" to "Mobile Hotspot is blocking temporary AP. Turn off Hotspot in Settings and retry."
                            ERROR_INCOMPATIBLE_MODE -> "CONFLICT" to "Another Wi-Fi hotspot or Wi-Fi Direct session is already active. Turn it off in Settings."
                            ERROR_NO_CHANNEL -> "ERROR" to "No Wi-Fi channel available right now."
                            else -> "ERROR" to "Temporary AP could not start (code $reason)$p2pNote."
                        }
                        runOnUiThread {
                            result.success(mapOf("ok" to false, "code" to code, "message" to msg))
                        }
                    }

                    override fun onStopped() {
                        hotspotReservation = null
                    }
                },
                Handler(Looper.getMainLooper())
            )
        } catch (se: SecurityException) {
            result.success(
                mapOf(
                    "ok" to false,
                    "code" to "PERMISSION_DENIED",
                    "message" to "Allow Nearby Wi-Fi / Location permission in Settings to create a temporary AP."
                )
            )
        } catch (e: Exception) {
            result.success(
                mapOf(
                    "ok" to false,
                    "code" to "CONFLICT",
                    "message" to (e.message ?: "Turn off Mobile Hotspot or enable Wi-Fi, then try again.")
                )
            )
        }
    }

    private fun connectToTempAp(ssid: String, password: String, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q || ssid.isBlank()) {
            result.success(false)
            return
        }
        // Always release any prior WifiNetworkSpecifier callback & stale process binding first.
        disconnectFromTempAp()
        try {
            val spec = WifiNetworkSpecifier.Builder()
                .setSsid(ssid)
                .apply { if (password.isNotEmpty()) setWpa2Passphrase(password) }
                .build()
            // Local-only sharing APs have no internet; remove NET_CAPABILITY_INTERNET so
            // ConnectivityService matches immediately instead of stalling/dropping.
            val req = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .setNetworkSpecifier(spec)
                .build()
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val handler = Handler(Looper.getMainLooper())
            var replied = false
            val cbRef = arrayOfNulls<ConnectivityManager.NetworkCallback>(1)
            val timeoutTask = Runnable {
                if (!replied) {
                    replied = true
                    disconnectFromTempAp()
                    runOnUiThread { result.success(false) }
                }
            }
            handler.postDelayed(timeoutTask, 15_000L)
            val cb = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    handler.removeCallbacks(timeoutTask)
                    if (apNetworkCallback !== cbRef[0]) return
                    apBoundNetwork = network
                    cm.bindProcessToNetwork(network)
                    if (!replied) {
                        replied = true
                        runOnUiThread { result.success(true) }
                    }
                }
                override fun onUnavailable() {
                    handler.removeCallbacks(timeoutTask)
                    if (apNetworkCallback === cbRef[0]) {
                        disconnectFromTempAp()
                    }
                    if (!replied) {
                        replied = true
                        runOnUiThread { result.success(false) }
                    }
                }
                override fun onLost(network: Network) {
                    if (apBoundNetwork == network) {
                        cm.bindProcessToNetwork(null)
                        apBoundNetwork = null
                        runOnUiThread { apChannel?.invokeMethod("apLost", null) }
                    }
                }
            }
            cbRef[0] = cb
            apNetworkCallback = cb
            cm.requestNetwork(req, cb)
        } catch (_: Exception) {
            disconnectFromTempAp()
            result.success(false)
        }
    }

    private fun launchFastFilePicker(result: MethodChannel.Result) {
        if (pendingPickResult != null) {
            result.success(null)
            return
        }
        pendingPickResult = result
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            @Suppress("DEPRECATION")
            startActivityForResult(intent, pickFileRequestCode)
        } catch (e: Exception) {
            pendingPickResult = null
            result.error("UNAVAILABLE", e.message ?: "Document picker unavailable", null)
        }
    }

    private fun resolveRealPath(uri: Uri): String? {
        try {
            if (uri.scheme == "file") {
                val p = uri.path
                if (p != null && File(p).let { it.isFile && it.canRead() }) return p
            }
            val auth = uri.authority ?: return null
            if (auth == "com.android.externalstorage.documents") {
                val docId = android.provider.DocumentsContract.getDocumentId(uri)
                val parts = docId.split(":")
                if (parts.size >= 2) {
                    val vol = parts[0]
                    val rel = parts.drop(1).joinToString(":")
                    val base = if (vol.equals("primary", ignoreCase = true)) {
                        "/storage/emulated/0"
                    } else {
                        "/storage/$vol"
                    }
                    val f = File("$base/$rel")
                    if (f.isFile && f.canRead()) return f.absolutePath
                }
            } else if (auth == "com.android.providers.downloads.documents") {
                val docId = android.provider.DocumentsContract.getDocumentId(uri)
                if (docId.startsWith("raw:")) {
                    val raw = docId.removePrefix("raw:")
                    if (File(raw).let { it.isFile && it.canRead() }) return raw
                }
            } else if (auth == "com.android.providers.media.documents") {
                val docId = android.provider.DocumentsContract.getDocumentId(uri)
                val parts = docId.split(":")
                if (parts.size == 2) {
                    val contentUri = when (parts[0]) {
                        "image" -> android.provider.MediaStore.Images.Media.EXTERNAL_CONTENT_URI
                        "video" -> android.provider.MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                        "audio" -> android.provider.MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
                        else -> null
                    }
                    if (contentUri != null) {
                        contentResolver.query(
                            contentUri,
                            arrayOf(android.provider.MediaStore.MediaColumns.DATA),
                            "_id=?",
                            arrayOf(parts[1]),
                            null,
                        )?.use { c ->
                            if (c.moveToFirst()) {
                                val path = c.getString(0)
                                if (!path.isNullOrBlank() && File(path).let { it.isFile && it.canRead() }) return path
                            }
                        }
                    }
                }
            }
        } catch (_: Exception) {}
        return null
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != pickFileRequestCode) return
        val cb = pendingPickResult ?: return
        pendingPickResult = null
        val uri = if (resultCode == android.app.Activity.RESULT_OK) data?.data else null
        if (uri == null) {
            cb.success(null)
            return
        }
        worker.execute {
            var name = "shared_file"
            var size = -1L
            try {
                contentResolver.query(
                    uri,
                    arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
                    null,
                    null,
                    null,
                )?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val ni = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        if (ni >= 0 && !cursor.isNull(ni)) name = cursor.getString(ni)
                        val si = cursor.getColumnIndex(OpenableColumns.SIZE)
                        if (si >= 0 && !cursor.isNull(si)) size = cursor.getLong(si)
                    }
                }
            } catch (_: Exception) {}

            // Zero-copy fast path: return real filesystem path in <10ms even for >1 GB files!
            val directPath = resolveRealPath(uri)
            if (directPath != null) {
                val f = File(directPath)
                runOnUiThread {
                    cb.success(
                        mapOf(
                            "path" to directPath,
                            "name" to name,
                            "size" to f.length(),
                            "zeroCopy" to true,
                        )
                    )
                }
                return@execute
            }

            // Fallback for virtual cloud URIs (e.g. Drive): stream into cache WITH live progress!
            try {
                val safe = name.replace(Regex("[^a-zA-Z0-9._-]"), "_")
                val tmpDir = File(cacheDir, "vaulty_pick").apply { mkdirs() }
                tmpDir.listFiles()?.forEach {
                    if (System.currentTimeMillis() - it.lastModified() > 2 * 3600 * 1000L) it.delete()
                }
                val outFile = File(tmpDir, "${System.currentTimeMillis()}_$safe")
                var copied = 0L
                var lastEmit = 0L
                val buf = ByteArray(1024 * 1024)
                val input = contentResolver.openInputStream(uri)
                    ?: error("Cannot open selected file")
                input.use { ins ->
                    outFile.outputStream().use { outs ->
                        while (true) {
                            val n = ins.read(buf)
                            if (n <= 0) break
                            outs.write(buf, 0, n)
                            copied += n
                            val now = System.currentTimeMillis()
                            if (now - lastEmit >= 120L) {
                                lastEmit = now
                                val cSnap = copied
                                val sSnap = size
                                val nSnap = name
                                runOnUiThread {
                                    apChannel?.invokeMethod(
                                        "pickProgress",
                                        mapOf(
                                            "copied" to cSnap,
                                            "total" to sSnap,
                                            "name" to nSnap,
                                        ),
                                    )
                                }
                            }
                        }
                    }
                }
                runOnUiThread {
                    cb.success(
                        mapOf(
                            "path" to outFile.absolutePath,
                            "name" to name,
                            "size" to copied,
                            "zeroCopy" to false,
                        )
                    )
                }
            } catch (e: Exception) {
                runOnUiThread {
                    cb.success(mapOf("error" to (e.message ?: "Failed to read file")))
                }
            }
        }
    }
}

package app.vaulty.vaulty

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat

/**
 * Keeps active Direct Share transfers alive in the background (with Temporary AP
 * and sockets intact), holds a low-latency Wi-Fi + partial wake lock to avoid
 * radio power-save throttling, and renders real-time progress in the notification
 * shade for both sender and receiver devices.
 */
class TransferForegroundService : Service() {
    private var wifiLock: WifiManager.WifiLock? = null
    private var wakeLock: PowerManager.WakeLock? = null

    private fun acquireLocks() {
        try {
            if (wifiLock == null) {
                val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
                val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                } else {
                    @Suppress("DEPRECATION")
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }
                wifiLock = wm.createWifiLock(mode, "vaulty:direct_share_wifi").apply {
                    setReferenceCounted(false)
                }
            }
            if (wifiLock?.isHeld == false) {
                wifiLock?.acquire()
            }
        } catch (_: Exception) {}
        try {
            if (wakeLock == null) {
                val pm = applicationContext.getSystemService(Context.POWER_SERVICE) as PowerManager
                wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "vaulty:direct_share_cpu").apply {
                    setReferenceCounted(false)
                }
            }
            if (wakeLock?.isHeld == false) {
                wakeLock?.acquire(30 * 60 * 1000L) // 30-min safety cap
            }
        } catch (_: Exception) {}
    }

    private fun releaseLocks() {
        try {
            if (wifiLock?.isHeld == true) wifiLock?.release()
        } catch (_: Exception) {}
        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        } catch (_: Exception) {}
    }

    override fun onDestroy() {
        releaseLocks()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureChannel(this)
        when (intent?.action) {
            ACTION_STOP -> {
                releaseLocks()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_FINISH -> {
                releaseLocks()
                val title = intent.getStringExtra(EXTRA_TITLE) ?: "Direct Share"
                val text = intent.getStringExtra(EXTRA_TEXT) ?: "Transfer finished"
                val nm = getSystemService(NotificationManager::class.java)
                val finished = buildNotification(
                    context = this,
                    title = title,
                    text = text,
                    progress = 0,
                    indeterminate = false,
                    ongoing = false,
                )
                stopForeground(STOP_FOREGROUND_DETACH)
                nm.notify(NOTIF_ID, finished)
                stopSelf()
                return START_NOT_STICKY
            }
            else -> {
                acquireLocks()
                val title = intent?.getStringExtra(EXTRA_TITLE) ?: "Direct Share"
                val text = intent?.getStringExtra(EXTRA_TEXT) ?: "Transferring…"
                val progress = intent?.getIntExtra(EXTRA_PROGRESS, 0) ?: 0
                val indeterminate = intent?.getBooleanExtra(EXTRA_INDETERMINATE, true) ?: true
                val notif = buildNotification(
                    context = this,
                    title = title,
                    text = text,
                    progress = progress,
                    indeterminate = indeterminate,
                    ongoing = true,
                )
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    startForeground(
                        NOTIF_ID,
                        notif,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
                    )
                } else {
                    startForeground(NOTIF_ID, notif)
                }
            }
        }
        return START_NOT_STICKY
    }

    companion object {
        private const val CHANNEL_ID = "vaulty_direct_share"
        private const val NOTIF_ID = 45789
        private const val ACTION_UPDATE = "app.vaulty.transfer.UPDATE"
        private const val ACTION_FINISH = "app.vaulty.transfer.FINISH"
        private const val ACTION_STOP = "app.vaulty.transfer.STOP"
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_TEXT = "text"
        private const val EXTRA_PROGRESS = "progress"
        private const val EXTRA_INDETERMINATE = "indeterminate"

        private fun ensureChannel(context: Context) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val nm = context.getSystemService(NotificationManager::class.java)
                if (nm.getNotificationChannel(CHANNEL_ID) == null) {
                    nm.createNotificationChannel(
                        NotificationChannel(
                            CHANNEL_ID,
                            "Direct Share transfers",
                            NotificationManager.IMPORTANCE_LOW,
                        ).apply {
                            description = "Shows live progress while sending or receiving files."
                            setShowBadge(false)
                            lockscreenVisibility = NotificationCompat.VISIBILITY_PRIVATE
                        }
                    )
                }
            }
        }

        private fun buildNotification(
            context: Context,
            title: String,
            text: String,
            progress: Int,
            indeterminate: Boolean,
            ongoing: Boolean,
        ) = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_vaulty)
            .setContentTitle(title)
            .setContentText(text)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setOngoing(ongoing)
            .setAutoCancel(!ongoing)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setContentIntent(
                PendingIntent.getActivity(
                    context,
                    NOTIF_ID,
                    Intent(context, MainActivity::class.java).apply {
                        flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                    },
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
            )
            .apply {
                if (ongoing) {
                    setProgress(100, progress.coerceIn(0, 100), indeterminate)
                }
            }
            .build()

        fun update(
            context: Context,
            title: String,
            text: String,
            progress: Int,
            indeterminate: Boolean,
        ) {
            try {
                ensureChannel(context)
                val intent = Intent(context, TransferForegroundService::class.java).apply {
                    action = ACTION_UPDATE
                    putExtra(EXTRA_TITLE, title)
                    putExtra(EXTRA_TEXT, text)
                    putExtra(EXTRA_PROGRESS, progress)
                    putExtra(EXTRA_INDETERMINATE, indeterminate)
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (_: Exception) {}
        }

        fun finish(context: Context, title: String, text: String) {
            try {
                val intent = Intent(context, TransferForegroundService::class.java).apply {
                    action = ACTION_FINISH
                    putExtra(EXTRA_TITLE, title)
                    putExtra(EXTRA_TEXT, text)
                }
                context.startService(intent)
            } catch (_: Exception) {
                try {
                    ensureChannel(context)
                    val nm = context.getSystemService(NotificationManager::class.java)
                    nm.notify(
                        NOTIF_ID,
                        buildNotification(context, title, text, 0, false, false),
                    )
                } catch (_: Exception) {}
            }
        }

        fun clear(context: Context) {
            try {
                context.stopService(Intent(context, TransferForegroundService::class.java))
                context.getSystemService(NotificationManager::class.java).cancel(NOTIF_ID)
            } catch (_: Exception) {}
        }
    }
}

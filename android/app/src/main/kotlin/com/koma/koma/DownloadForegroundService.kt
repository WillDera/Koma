package com.koma.koma

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat

/**
 * Foreground service for the chapter download queue (Mihon DownloadService
 * parity). Keeps the process alive and unfrozen while the queue runs in the
 * Flutter UI isolate, so minimizing the app does not pause or fail downloads.
 */
class DownloadForegroundService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        running = true
        ensureChannel(this)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val title = intent?.getStringExtra(EXTRA_TITLE) ?: "Downloading chapters"
        val body = intent?.getStringExtra(EXTRA_BODY) ?: "Preparing queue"
        val done = intent?.getIntExtra(EXTRA_DONE, 0) ?: 0
        val total = intent?.getIntExtra(EXTRA_TOTAL, 0) ?: 0
        try {
            val notification = buildNotification(this, title, body, done, total)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (e: Throwable) {
            Log.w(TAG, "startForeground failed", e)
            running = false
            stopSelf()
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        running = false
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (_: Throwable) {
        }
        super.onDestroy()
    }

    companion object {
        private const val TAG = "DownloadService"
        private const val CHANNEL_ID = "downloader_progress"
        private const val NOTIFICATION_ID = 1199
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_BODY = "body"
        private const val EXTRA_DONE = "done"
        private const val EXTRA_TOTAL = "total"

        @Volatile
        var running = false
            private set

        fun start(context: Context, title: String, body: String, done: Int, total: Int) {
            val app = context.applicationContext
            try {
                val intent = Intent(app, DownloadForegroundService::class.java).apply {
                    putExtra(EXTRA_TITLE, title)
                    putExtra(EXTRA_BODY, body)
                    putExtra(EXTRA_DONE, done)
                    putExtra(EXTRA_TOTAL, total)
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    app.startForegroundService(intent)
                } else {
                    app.startService(intent)
                }
            } catch (e: Throwable) {
                Log.w(TAG, "start failed", e)
            }
        }

        fun update(context: Context, title: String, body: String, done: Int, total: Int) {
            if (!running) return
            val app = context.applicationContext
            try {
                ensureChannel(app)
                val notification = buildNotification(app, title, body, done, total)
                NotificationManagerCompat.from(app)
                    .notify(NOTIFICATION_ID, notification)
            } catch (e: Throwable) {
                Log.w(TAG, "update failed", e)
            }
        }

        fun stop(context: Context) {
            val app = context.applicationContext
            running = false
            try {
                app.stopService(Intent(app, DownloadForegroundService::class.java))
            } catch (e: Throwable) {
                Log.w(TAG, "stop failed", e)
            }
            try {
                NotificationManagerCompat.from(app).cancel(NOTIFICATION_ID)
            } catch (_: Throwable) {
            }
        }

        fun ensureChannel(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val manager =
                context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (manager.getNotificationChannel(CHANNEL_ID) != null) return
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Download progress",
                NotificationManager.IMPORTANCE_LOW,
            )
            channel.description = "Chapter download progress"
            channel.setShowBadge(false)
            manager.createNotificationChannel(channel)
        }

        private fun buildNotification(
            context: Context,
            title: String,
            body: String,
            done: Int,
            total: Int,
        ): Notification {
            val builder = NotificationCompat.Builder(context, CHANNEL_ID)
                .setContentTitle(title.ifBlank { "Downloading chapters" })
                .setContentText(body.ifBlank { "Preparing queue" })
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setOnlyAlertOnce(true)
                .setOngoing(true)
                .setSilent(true)
            if (total > 0) {
                builder.setProgress(total, done.coerceIn(0, total), false)
            } else {
                builder.setProgress(0, 0, true)
            }
            return builder.build()
        }
    }
}

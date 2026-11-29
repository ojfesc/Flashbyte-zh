package com.flashbyte

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log

/**
 * 传输期间的前台服务。
 *
 * 前台服务只提高进程优先级；这里同时持有 CPU 唤醒锁与 Wi-Fi 锁，避免熄屏后
 * 设备休眠导致 socket 回调和文件读写停止。锁在服务存活期间持有，服务停止时释放。
 */
class TransferForegroundService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        return try {
            createChannel()
            startForeground(NOTIFICATION_ID, buildNotification())
            acquireTransferLocks()
            START_NOT_STICKY
        } catch (error: Exception) {
            // 系统拒绝启动前台服务（例如后台启动限制）时直接退出，不影响传输逻辑。
            Log.w(TAG, "Unable to run the transfer foreground service", error)
            releaseTransferLocks()
            stopSelf()
            START_NOT_STICKY
        }
    }

    override fun onDestroy() {
        releaseTransferLocks()
        @Suppress("DEPRECATION")
        stopForeground(true)
        super.onDestroy()
    }

    /** 持有 CPU 与 Wi-Fi，避免熄屏后传输线程被挂起。 */
    private fun acquireTransferLocks() {
        if (wakeLock?.isHeld != true) {
            try {
                val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
                wakeLock = powerManager.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK,
                    WAKE_LOCK_TAG
                ).apply {
                    setReferenceCounted(false)
                    acquire(LOCK_TIMEOUT_MS)
                }
                Log.i(TAG, "CPU wake lock acquired")
            } catch (error: Exception) {
                Log.w(TAG, "Unable to acquire the CPU wake lock", error)
            }
        }

        if (wifiLock?.isHeld != true) {
            try {
                val wifiManager =
                    applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
                @Suppress("DEPRECATION")
                val mode = WifiManager.WIFI_MODE_FULL_HIGH_PERF
                wifiLock = wifiManager.createWifiLock(mode, WIFI_LOCK_TAG).apply {
                    setReferenceCounted(false)
                    acquire()
                }
                Log.i(TAG, "Wi-Fi lock acquired")
            } catch (error: Exception) {
                Log.w(TAG, "Unable to acquire the Wi-Fi lock", error)
            }
        }
    }

    /** 释放本服务持有的锁；未持有的锁不调用 release。 */
    private fun releaseTransferLocks() {
        try {
            if (wakeLock?.isHeld == true) {
                wakeLock?.release()
            }
        } catch (error: Exception) {
            Log.w(TAG, "Unable to release the CPU wake lock", error)
        } finally {
            wakeLock = null
        }

        try {
            if (wifiLock?.isHeld == true) {
                wifiLock?.release()
            }
        } catch (error: Exception) {
            Log.w(TAG, "Unable to release the Wi-Fi lock", error)
        } finally {
            wifiLock = null
        }
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return
        }
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        // 旧渠道建立时用了 IMPORTANCE_MIN，系统不会修改已存在渠道的重要性，
        // 因此改用新渠道并删除旧渠道。
        try {
            manager.deleteNotificationChannel(LEGACY_CHANNEL_ID)
        } catch (error: Exception) {
            Log.w(TAG, "Unable to delete the legacy notification channel", error)
        }

        if (manager.getNotificationChannel(CHANNEL_ID) != null) {
            return
        }
        val channel = NotificationChannel(
            CHANNEL_ID,
            getString(R.string.transfer_service_channel_name),
            NotificationManager.IMPORTANCE_LOW
        )
        channel.setShowBadge(false)
        channel.setSound(null, null)
        channel.enableVibration(false)
        manager.createNotificationChannel(channel)
    }

    private fun buildNotification(): Notification {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setContentTitle(getString(R.string.transfer_service_title))
            .setContentText(getString(R.string.transfer_service_text))
            .setSmallIcon(R.drawable.ic_notification)
            .setOngoing(true)
            .build()
    }

    companion object {
        private const val TAG = "FlashbyteFGS"
        private const val CHANNEL_ID = "flashbyte_transfer_service_v2"
        private const val LEGACY_CHANNEL_ID = "flashbyte_transfer_service"
        private const val NOTIFICATION_ID = 8060
        private const val WAKE_LOCK_TAG = "Flashbyte:Transfer"
        private const val WIFI_LOCK_TAG = "Flashbyte:Transfer"

        /** 锁最长持有 6 小时，防止异常情况下长期占用。 */
        private const val LOCK_TIMEOUT_MS = 6 * 60 * 60 * 1000L

        /** 启动前台服务；返回 false 表示系统拒绝了本次启动。 */
        fun start(context: Context): Boolean {
            return try {
                val intent = Intent(context, TransferForegroundService::class.java)
                val component = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                component != null
            } catch (error: Exception) {
                // 后台启动受限、通知权限被撤销等情况会走到这里。
                Log.w(TAG, "Unable to start the transfer foreground service", error)
                false
            }
        }

        fun stop(context: Context) {
            try {
                context.stopService(Intent(context, TransferForegroundService::class.java))
            } catch (error: Exception) {
                Log.w(TAG, "Unable to stop the transfer foreground service", error)
            }
        }
    }
}

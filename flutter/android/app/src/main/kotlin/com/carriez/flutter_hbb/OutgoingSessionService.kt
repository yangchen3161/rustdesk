package com.carriez.flutter_hbb

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import ffi.FFI

class OutgoingSessionService : Service() {
    companion object {
        const val DEFAULT_BACKGROUND_TIMEOUT_MS = 30_000L
        const val SCREEN_OFF_TIMEOUT_MS = 10_000L
        private const val MIN_BACKGROUND_TIMEOUT_MS = 1_000L
        private const val MAX_BACKGROUND_TIMEOUT_MS = DEFAULT_BACKGROUND_TIMEOUT_MS

        private const val ACTION_BEGIN_SESSION = "outgoing.begin"
        private const val ACTION_END_SESSION = "outgoing.end"
        private const val ACTION_SYNC_SESSIONS = "outgoing.sync"
        private const val ACTION_STOP_ALL = "outgoing.stopAll"
        private const val ACTION_SET_BACKGROUNDED = "outgoing.setBackgrounded"
        private const val EXTRA_SESSION_ID = "sessionId"
        private const val EXTRA_BACKGROUNDED = "backgrounded"
        private const val EXTRA_TIMEOUT_MS = "timeoutMs"
        private const val CHANNEL_ID = "kapidesk_outgoing_session"
        private const val NOTIFY_ID = 2
        private const val TAG = "OutgoingSessionService"

        // Channel and service callbacks share the main thread. A page can close
        // before Android delivers its accepted startForegroundService request.
        private val requestedSessions = mutableSetOf<String>()
        private val pendingStartResults = linkedMapOf<String, MutableList<(Boolean) -> Unit>>()
        private var running: OutgoingSessionService? = null
        private var appBackgrounded = false
        private var backgroundTimeoutMs = DEFAULT_BACKGROUND_TIMEOUT_MS

        private fun clampTimeoutMs(timeoutMs: Long): Long =
            timeoutMs.coerceIn(MIN_BACKGROUND_TIMEOUT_MS, MAX_BACKGROUND_TIMEOUT_MS)

        fun beginSession(context: Context, sessionId: String, onResult: (Boolean) -> Unit) {
            if (sessionId.isEmpty()) {
                onResult(false)
                return
            }
            running?.let { service ->
                requestedSessions.add(sessionId)
                service.activeSessions.add(sessionId)
                onResult(true)
                return
            }
            pendingStartResults[sessionId]?.let {
                it.add(onResult)
                return
            }
            val intent = Intent(context, OutgoingSessionService::class.java)
                .setAction(ACTION_BEGIN_SESSION).putExtra(EXTRA_SESSION_ID, sessionId)
            val started = try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (e: IllegalStateException) {
                // Includes ForegroundServiceStartNotAllowedException on Android 12+.
                Log.w(TAG, "Outgoing keepalive start denied", e)
                onResult(false)
                return
            } catch (e: SecurityException) {
                Log.w(TAG, "Outgoing keepalive permission denied", e)
                onResult(false)
                return
            }
            if (started == null) {
                Log.w(TAG, "Outgoing keepalive start returned null")
                onResult(false)
                return
            }
            requestedSessions.add(sessionId)
            pendingStartResults[sessionId] = mutableListOf(onResult)
        }

        private fun resolvePendingStarts() {
            for (id in pendingStartResults.keys.toList()) {
                val requested = id in requestedSessions
                if (requested && running == null) continue
                pendingStartResults.remove(id)?.forEach { it(requested) }
            }
        }

        private fun clearRequests() {
            requestedSessions.clear()
            appBackgrounded = false
            backgroundTimeoutMs = DEFAULT_BACKGROUND_TIMEOUT_MS
            resolvePendingStarts()
        }

        fun endSession(context: Context, sessionId: String) {
            if (requestedSessions.remove(sessionId)) {
                resolvePendingStarts()
                sendStopCommand(context, ACTION_END_SESSION, sessionId)
            }
        }

        fun endByPrefix(context: Context, prefix: String) {
            if (requestedSessions.removeAll { it.startsWith(prefix) }) {
                resolvePendingStarts()
                sendStopCommand(context, ACTION_SYNC_SESSIONS, null)
            }
        }

        fun stopAll(context: Context) {
            clearRequests()
            sendStopCommand(context, ACTION_STOP_ALL, null)
        }

        fun setAppBackgrounded(
            context: Context,
            backgrounded: Boolean,
            timeoutMs: Long = DEFAULT_BACKGROUND_TIMEOUT_MS
        ) {
            val clampedTimeoutMs = clampTimeoutMs(timeoutMs)
            val service = running
            if (service == null) {
                if (backgrounded && requestedSessions.isNotEmpty()) {
                    appBackgrounded = true
                    backgroundTimeoutMs = clampedTimeoutMs
                } else if (!backgrounded) {
                    appBackgrounded = false
                    backgroundTimeoutMs = DEFAULT_BACKGROUND_TIMEOUT_MS
                }
                return
            }
            appBackgrounded = backgrounded
            backgroundTimeoutMs = if (backgrounded) clampedTimeoutMs else DEFAULT_BACKGROUND_TIMEOUT_MS
            val intent = Intent(context, OutgoingSessionService::class.java)
                .setAction(ACTION_SET_BACKGROUNDED)
                .putExtra(EXTRA_BACKGROUNDED, backgrounded)
                .putExtra(EXTRA_TIMEOUT_MS, clampedTimeoutMs)
            try {
                if (context.startService(intent) == null) {
                    service.applyBackgroundState(backgrounded, clampedTimeoutMs)
                }
            } catch (e: IllegalStateException) {
                Log.w(TAG, "Applying outgoing keepalive background state in process", e)
                service.applyBackgroundState(backgrounded, clampedTimeoutMs)
            } catch (e: SecurityException) {
                Log.w(TAG, "Outgoing keepalive background command denied", e)
                service.applyBackgroundState(backgrounded, clampedTimeoutMs)
            }
        }

        private fun sendStopCommand(context: Context, action: String, sessionId: String?) {
            val service = running ?: return
            val intent = Intent(context, OutgoingSessionService::class.java)
                .setAction(action).putExtra(EXTRA_SESSION_ID, sessionId)
            try {
                if (context.startService(intent) == null) service.finishClosedSessions()
            } catch (e: IllegalStateException) {
                Log.w(TAG, "Finishing outgoing keepalive in process", e)
                service.finishClosedSessions()
            } catch (e: SecurityException) {
                Log.w(TAG, "Outgoing keepalive stop command denied", e)
                service.finishClosedSessions()
            }
        }
    }

    private val activeSessions = LinkedHashSet<String>()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var lastStartId = 0
    private var wifiLock: WifiManager.WifiLock? = null
    private var screenOffReceiverRegistered = false
    private var screenOffCapped = false
    private var backgroundDeadlineUptimeMs = 0L

    internal val activeWifiLockForTest: WifiManager.WifiLock?
        get() = wifiLock

    internal val isWifiLockHeldForTest: Boolean
        get() = wifiLock?.isHeld == true

    private val backgroundTimeoutRunnable = Runnable {
        backgroundDeadlineUptimeMs = 0L
        if (running !== this) return@Runnable
        Log.i(TAG, "Background keepalive timeout reached; stopping outgoing keepalive service")
        running = null
        clearRequests()
        activeSessions.clear()
        stopServiceCleanup()
        stopForegroundCompat()
        stopSelf(lastStartId)
    }

    private val screenOffReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != Intent.ACTION_SCREEN_OFF) return
            if (running !== this@OutgoingSessionService || activeSessions.isEmpty()) return
            screenOffCapped = true
            clampActiveTimeout(SCREEN_OFF_TIMEOUT_MS)
        }
    }

    private val notification by lazy {
        val label = getString(R.string.outgoing_session_notification)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(CHANNEL_ID, label, NotificationManager.IMPORTANCE_LOW)
            channel.setSound(null, null)
            channel.enableVibration(false)
            val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            manager.createNotificationChannel(channel)
        }
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0
        NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_stat_logo)
            .setContentTitle(getString(R.string.app_name))
            .setContentText(label)
            .setContentIntent(PendingIntent.getActivity(this, NOTIFY_ID, intent, flags))
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setSilent(true)
            .setOngoing(true)
            .build()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        lastStartId = startId
        // Even an end-only or already cancelled start must satisfy the FGS deadline.
        val promoted = try {
            ensureForegroundNotification()
            true
        } catch (e: IllegalStateException) {
            Log.w(TAG, "Outgoing keepalive promotion denied", e)
            false
        } catch (e: SecurityException) {
            Log.w(TAG, "Outgoing keepalive promotion permission denied", e)
            false
        }
        if (!promoted) {
            running = null
            clearRequests()
            stopServiceCleanup()
            stopSelf(startId)
            return START_NOT_STICKY
        }
        running = this
        // Commands can arrive after a page closes or a newer engine starts.
        activeSessions.addAll(requestedSessions)
        resolvePendingStarts()
        finishClosedSessions()
        if (running === this && activeSessions.isNotEmpty()) {
            acquireWifiLock()
            registerScreenOffReceiver()
            if (intent?.action == ACTION_SET_BACKGROUNDED) {
                val backgrounded = intent.getBooleanExtra(EXTRA_BACKGROUNDED, appBackgrounded)
                val timeoutMs = intent.getLongExtra(EXTRA_TIMEOUT_MS, backgroundTimeoutMs)
                applyBackgroundState(backgrounded, timeoutMs)
            } else if (appBackgrounded) {
                applyBackgroundState(true, backgroundTimeoutMs)
            }
        }
        return START_NOT_STICKY
    }

    private fun ensureForegroundNotification() {
        if (running === this) return
        when {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE ->
                startForeground(NOTIFY_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ->
                startForeground(NOTIFY_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_NONE)
            else -> startForeground(NOTIFY_ID, notification)
        }
    }

    private fun applyBackgroundState(backgrounded: Boolean, timeoutMs: Long) {
        if (running !== this || activeSessions.isEmpty()) {
            cancelBackgroundTimeout()
            return
        }
        if (!backgrounded) {
            screenOffCapped = false
            cancelBackgroundTimeout()
            return
        }
        val effectiveDelayMs = if (screenOffCapped) {
            minOf(clampTimeoutMs(timeoutMs), SCREEN_OFF_TIMEOUT_MS)
        } else {
            clampTimeoutMs(timeoutMs)
        }
        if (backgroundDeadlineUptimeMs > 0L) {
            val remainingMs = (backgroundDeadlineUptimeMs - SystemClock.uptimeMillis()).coerceAtLeast(0L)
            if (remainingMs <= effectiveDelayMs) {
                return
            }
        }
        scheduleBackgroundTimeout(effectiveDelayMs)
    }

    private fun clampActiveTimeout(maxDelayMs: Long) {
        val clampedMax = clampTimeoutMs(maxDelayMs)
        if (backgroundDeadlineUptimeMs > 0L) {
            val remainingMs = (backgroundDeadlineUptimeMs - SystemClock.uptimeMillis()).coerceAtLeast(0L)
            if (remainingMs <= clampedMax) {
                return
            }
        }
        scheduleBackgroundTimeout(clampedMax)
    }

    private fun scheduleBackgroundTimeout(delayMs: Long) {
        mainHandler.removeCallbacks(backgroundTimeoutRunnable)
        backgroundDeadlineUptimeMs = SystemClock.uptimeMillis() + delayMs
        mainHandler.postDelayed(backgroundTimeoutRunnable, delayMs)
    }

    private fun cancelBackgroundTimeout() {
        mainHandler.removeCallbacks(backgroundTimeoutRunnable)
        backgroundDeadlineUptimeMs = 0L
    }

    @Suppress("DEPRECATION")
    private fun acquireWifiLock() {
        if (wifiLock?.isHeld == true) return
        try {
            val wifiManager = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                ?: return
            val lockMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            val lock = wifiLock ?: wifiManager.createWifiLock(lockMode, "$TAG:Keepalive").apply {
                setReferenceCounted(false)
            }
            wifiLock = lock
            if (!lock.isHeld) {
                lock.acquire()
            }
        } catch (e: SecurityException) {
            Log.w(TAG, "Outgoing keepalive WifiLock permission denied", e)
        } catch (e: RuntimeException) {
            Log.w(TAG, "Outgoing keepalive WifiLock acquire failed", e)
        }
    }

    private fun releaseWifiLock() {
        val lock = wifiLock ?: return
        wifiLock = null
        try {
            if (lock.isHeld) {
                lock.release()
            }
        } catch (e: RuntimeException) {
            Log.w(TAG, "Outgoing keepalive WifiLock release failed", e)
        }
    }

    @Suppress("UnspecifiedRegisterReceiverFlag")
    private fun registerScreenOffReceiver() {
        if (screenOffReceiverRegistered) return
        val filter = IntentFilter(Intent.ACTION_SCREEN_OFF)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(screenOffReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                registerReceiver(screenOffReceiver, filter)
            }
            screenOffReceiverRegistered = true
        } catch (e: RuntimeException) {
            Log.w(TAG, "Failed to register screen-off receiver", e)
        }
    }

    private fun unregisterScreenOffReceiver() {
        if (!screenOffReceiverRegistered) return
        screenOffReceiverRegistered = false
        try {
            unregisterReceiver(screenOffReceiver)
        } catch (_: IllegalArgumentException) {
            // Receiver was already unregistered by the platform.
        } catch (e: RuntimeException) {
            Log.w(TAG, "Failed to unregister screen-off receiver", e)
        }
    }

    private fun stopServiceCleanup() {
        cancelBackgroundTimeout()
        screenOffCapped = false
        unregisterScreenOffReceiver()
        releaseWifiLock()
    }

    private fun finishClosedSessions() {
        activeSessions.retainAll(requestedSessions)
        if (activeSessions.isEmpty()) {
            running = null
            appBackgrounded = false
            backgroundTimeoutMs = DEFAULT_BACKGROUND_TIMEOUT_MS
            stopServiceCleanup()
            stopForegroundCompat()
            stopSelf(lastStartId)
        }
    }

    @Suppress("DEPRECATION")
    private fun stopForegroundCompat() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) stopForeground(STOP_FOREGROUND_REMOVE)
        else stopForeground(true)
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.cancel(NOTIFY_ID)
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        try {
            FFI.closeAllSessions()
        } finally {
            running = null
            clearRequests()
            activeSessions.clear()
            stopServiceCleanup()
            stopForegroundCompat()
            stopSelf()
            super.onTaskRemoved(rootIntent)
        }
    }

    override fun onDestroy() {
        if (running === this) {
            running = null
            clearRequests()
        }
        activeSessions.clear()
        stopServiceCleanup()
        stopForegroundCompat()
        super.onDestroy()
    }
}

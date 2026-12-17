package com.carriez.flutter_hbb

import android.app.AlarmManager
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
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import ffi.FFI

class OutgoingSessionService : Service() {
    companion object {
        const val DEFAULT_BACKGROUND_TIMEOUT_MS = 30_000L
        const val SCREEN_OFF_TIMEOUT_MS = 10_000L
        private const val MIN_BACKGROUND_TIMEOUT_MS = 1_000L
        // Upper bound matches MobileKeepaliveMode.continuous (30 minutes) so
        // 3-minute and continuous modes are honored natively on Android.
        private const val MAX_BACKGROUND_TIMEOUT_MS = 30 * 60_000L

        private const val ACTION_BEGIN_SESSION = "outgoing.begin"
        private const val ACTION_END_SESSION = "outgoing.end"
        private const val ACTION_SYNC_SESSIONS = "outgoing.sync"
        private const val ACTION_STOP_ALL = "outgoing.stopAll"
        private const val ACTION_CHECK_TIMEOUT = "outgoing.checkTimeout"
        private const val MAX_EXPIRED_SESSIONS = 256
        private const val EXTRA_SESSION_ID = "sessionId"
        private const val CHANNEL_ID = "kapidesk_outgoing_session"
        private const val NOTIFY_ID = 2
        private const val TAG = "OutgoingSessionService"

        // Channel and service callbacks share the main thread. A page can close
        // before Android delivers its accepted startForegroundService request.
        private val requestedSessions = mutableSetOf<String>()
        private val pendingStartResults = linkedMapOf<String, MutableList<(Boolean) -> Unit>>()
        private var running: OutgoingSessionService? = null
        private val backgroundedEngines = mutableMapOf<String, Long>()
        private val sessionDeadlines = linkedMapOf<String, Long>()
        private val expiredSessions = linkedSetOf<String>()

        private fun enginePrefix(id: String) = id.substringBefore(':') + ":"

        fun consumeExpiredSessions(prefix: String): List<String> {
            val ids = expiredSessions.filter { it.startsWith(prefix) }
            expiredSessions.removeAll(ids.toSet())
            return ids.map { it.removePrefix(prefix) }
        }

        private fun clampTimeoutMs(timeoutMs: Long): Long =
            timeoutMs.coerceIn(MIN_BACKGROUND_TIMEOUT_MS, MAX_BACKGROUND_TIMEOUT_MS)

        fun beginSession(context: Context, sessionId: String, onResult: (Boolean) -> Unit) {
            if (sessionId.isEmpty() || sessionId in expiredSessions) {
                onResult(false)
                return
            }
            running?.let { service ->
                requestSession(context, sessionId)
                service.activeSessions.add(sessionId)
                service.updateWatchdog()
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
            requestSession(context, sessionId)
            pendingStartResults[sessionId] = mutableListOf(onResult)
        }

        private fun requestSession(context: Context, id: String) {
            if (!requestedSessions.add(id)) return
            backgroundDelay(context, backgroundedEngines[enginePrefix(id)])?.let {
                armSession(id, SystemClock.elapsedRealtime() + it)
            }
        }

        private fun backgroundDelay(context: Context, timeout: Long?): Long? {
            val power = context.getSystemService(Context.POWER_SERVICE) as PowerManager
            return if (power.isInteractive) timeout
                else minOf(timeout ?: SCREEN_OFF_TIMEOUT_MS, SCREEN_OFF_TIMEOUT_MS)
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
            sessionDeadlines.clear()
            backgroundedEngines.clear()
            resolvePendingStarts()
        }

        private fun clearBackgroundIfIdle(prefix: String) {
            if (requestedSessions.none { it.startsWith(prefix) }) backgroundedEngines.remove(prefix)
        }

        fun endSession(context: Context, sessionId: String, successor: String? = null) {
            val deadline = sessionDeadlines.remove(sessionId)
            if (successor != null && successor in requestedSessions) {
                val inherited = if (sessionId in expiredSessions) SystemClock.elapsedRealtime() else deadline
                if (inherited != null) {
                    armSession(successor, inherited)
                    running?.updateWatchdog()
                }
            }
            if (requestedSessions.remove(sessionId)) {
                clearBackgroundIfIdle(enginePrefix(sessionId))
                resolvePendingStarts()
                sendStopCommand(context, ACTION_END_SESSION, sessionId)
            }
        }

        fun endByPrefix(context: Context, prefix: String) {
            backgroundedEngines.remove(prefix)
            sessionDeadlines.keys.removeAll { it.startsWith(prefix) }
            expiredSessions.removeAll { it.startsWith(prefix) }
            if (requestedSessions.removeAll { it.startsWith(prefix) }) {
                resolvePendingStarts()
                sendStopCommand(context, ACTION_SYNC_SESSIONS, null)
            }
        }

        fun stopAll(context: Context) {
            expiredSessions.clear()
            clearRequests()
            sendStopCommand(context, ACTION_STOP_ALL, null)
        }

        fun setAppBackgrounded(
            context: Context,
            prefix: String,
            backgrounded: Boolean,
            timeoutMs: Long = DEFAULT_BACKGROUND_TIMEOUT_MS
        ) {
            // The channel and service both run on the main looper. Expire first:
            // a wake/resume may arrive before the sleeping Handler or alarm.
            expireOverdueSessions()
            if (backgrounded && requestedSessions.any { it.startsWith(prefix) }) {
                val timeout = clampTimeoutMs(timeoutMs)
                backgroundedEngines[prefix] = timeout
                val deadline = SystemClock.elapsedRealtime() + (backgroundDelay(context, timeout) ?: timeout)
                requestedSessions.filter { it.startsWith(prefix) }.forEach { armSession(it, deadline) }
            } else {
                backgroundedEngines.remove(prefix)
                sessionDeadlines.keys.removeAll { it.startsWith(prefix) }
            }
            running?.finishClosedSessions()
        }

        private fun armSession(id: String, deadline: Long) {
            sessionDeadlines[id] = minOf(sessionDeadlines[id] ?: deadline, deadline)
        }

        private fun capScreenOffSessions() {
            val deadline = SystemClock.elapsedRealtime() + SCREEN_OFF_TIMEOUT_MS
            requestedSessions.forEach { armSession(it, deadline) }
        }

        private fun expireOverdueSessions() {
            val now = SystemClock.elapsedRealtime()
            val overdue = sessionDeadlines.filterValues { now >= it }.keys
            for (id in overdue) {
                sessionDeadlines.remove(id)
                requestedSessions.remove(id)
                clearBackgroundIfIdle(enginePrefix(id))
                expiredSessions.add(id)
                if (expiredSessions.size > MAX_EXPIRED_SESSIONS) {
                    expiredSessions.remove(expiredSessions.first())
                }
            }
            if (overdue.isNotEmpty()) resolvePendingStarts()
        }

        private fun sendStopCommand(context: Context, action: String, sessionId: String?) {
            val service = running ?: return
            if (sessionDeadlines.isEmpty()) service.releaseWatchdogWakeLock()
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
    internal var wifiLockMode = 0
        private set
    private var wakeAlarm: PendingIntent? = null
    private var watchdogWakeLock: PowerManager.WakeLock? = null
    private var wakeLockDeadline: Long? = null

    internal val activeWifiLockForTest: WifiManager.WifiLock?
        get() = wifiLock

    internal val isWifiLockHeldForTest: Boolean
        get() = wifiLock?.isHeld == true

    private val backgroundTimeoutRunnable = Runnable {
        if (running !== this) return@Runnable
        expireOverdueSessions()
        finishClosedSessions()
    }

    private val screenOffReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (running !== this@OutgoingSessionService) return
            if (intent?.action == Intent.ACTION_SCREEN_OFF) {
                capScreenOffSessions()
            }
            backgroundTimeoutRunnable.run()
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
        if (intent?.action == ACTION_CHECK_TIMEOUT && running === this) {
            backgroundTimeoutRunnable.run()
            return START_NOT_STICKY
        }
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
        if (!(getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive) {
            capScreenOffSessions()
        }
        expireOverdueSessions()
        resolvePendingStarts()
        finishClosedSessions()
        if (running === this) registerScreenOffReceiver()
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

    private fun updateWatchdog() {
        mainHandler.removeCallbacks(backgroundTimeoutRunnable)
        val deadline = sessionDeadlines.values.minOrNull()
        if (deadline == null) {
            releaseWatchdogWakeLock()
            cancelWakeAlarm()
        } else {
            val delayMs = (deadline - SystemClock.elapsedRealtime()).coerceIn(0L, MAX_BACKGROUND_TIMEOUT_MS)
            holdWatchdogWakeLock(deadline, delayMs)
            mainHandler.postDelayed(backgroundTimeoutRunnable, delayMs)
            try {
                val intent = Intent(this, OutgoingSessionService::class.java).setAction(ACTION_CHECK_TIMEOUT)
                val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0
                val alarm = wakeAlarm ?: PendingIntent.getService(this, 0, intent, flags)
                wakeAlarm = alarm
                val alarms = getSystemService(Context.ALARM_SERVICE) as AlarmManager
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    alarms.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, deadline, alarm)
                } else {
                    alarms.set(AlarmManager.ELAPSED_REALTIME_WAKEUP, deadline, alarm)
                }
            } catch (e: RuntimeException) {
                // Includes SecurityException. The Handler and wake receiver remain armed.
                Log.w(TAG, "Outgoing keepalive wake alarm unavailable", e)
            }
        }
        acquireWifiLock()
    }

    private fun holdWatchdogWakeLock(deadline: Long, delayMs: Long) {
        try {
            if (wakeLockDeadline == deadline && watchdogWakeLock?.isHeld == true) return
            releaseWatchdogWakeLock()
            val power = getSystemService(Context.POWER_SERVICE) as PowerManager
            val lock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "$TAG:Watchdog")
            lock.setReferenceCounted(false)
            // Keep the Handler running with the screen off. The platform timeout
            // also bounds the hold if service cleanup cannot run.
            lock.acquire(delayMs + 1_000L)
            watchdogWakeLock = lock
            wakeLockDeadline = deadline
        } catch (e: RuntimeException) {
            // Includes SecurityException. The elapsed-realtime alarm remains armed.
            Log.w(TAG, "Outgoing watchdog WakeLock unavailable", e)
        }
    }

    private fun releaseWatchdogWakeLock() {
        val lock = watchdogWakeLock ?: return
        watchdogWakeLock = null
        wakeLockDeadline = null
        try {
            if (lock.isHeld) lock.release()
        } catch (e: RuntimeException) {
            Log.w(TAG, "Outgoing watchdog WakeLock release failed", e)
        }
    }

    private fun cancelWakeAlarm() {
        val alarm = wakeAlarm ?: return
        wakeAlarm = null
        try {
            (getSystemService(Context.ALARM_SERVICE) as AlarmManager).cancel(alarm)
            alarm.cancel()
        } catch (e: RuntimeException) {
            Log.w(TAG, "Outgoing keepalive wake alarm cancellation failed", e)
        }
    }

    @Suppress("DEPRECATION")
    private fun acquireWifiLock() {
        // Q–T low latency requires foreground + screen on. From U, Android
        // maps high performance to low latency regardless of the requested mode.
        val lockMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE ||
            (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && sessionDeadlines.isEmpty())) {
            WifiManager.WIFI_MODE_FULL_LOW_LATENCY
        } else {
            WifiManager.WIFI_MODE_FULL_HIGH_PERF
        }
        if (wifiLock?.isHeld == true && wifiLockMode == lockMode) return
        releaseWifiLock()
        try {
            val wifiManager = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                ?: return
            val lock = wifiManager.createWifiLock(lockMode, "$TAG:Keepalive").apply {
                setReferenceCounted(false)
            }
            wifiLockMode = lockMode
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
        val filter = IntentFilter(Intent.ACTION_SCREEN_OFF).apply { addAction(Intent.ACTION_SCREEN_ON) }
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
        mainHandler.removeCallbacks(backgroundTimeoutRunnable)
        cancelWakeAlarm()
        releaseWatchdogWakeLock()
        unregisterScreenOffReceiver()
        releaseWifiLock()
    }

    private fun finishClosedSessions() {
        activeSessions.retainAll(requestedSessions)
        if (activeSessions.isEmpty()) {
            running = null
            stopServiceCleanup()
            stopForegroundCompat()
            stopSelf(lastStartId)
        } else {
            updateWatchdog()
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

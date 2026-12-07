package com.carriez.flutter_hbb

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import ffi.FFI

class OutgoingSessionService : Service() {
    companion object {
        private const val ACTION_BEGIN_SESSION = "outgoing.begin"
        private const val ACTION_END_SESSION = "outgoing.end"
        private const val ACTION_SYNC_SESSIONS = "outgoing.sync"
        private const val ACTION_STOP_ALL = "outgoing.stopAll"
        private const val EXTRA_SESSION_ID = "sessionId"
        private const val CHANNEL_ID = "kapidesk_outgoing_session"
        private const val NOTIFY_ID = 2
        private const val TAG = "OutgoingSessionService"

        // Channel and service callbacks share the main thread. A page can close
        // before Android delivers its accepted startForegroundService request.
        private val requestedSessions = mutableSetOf<String>()
        private val pendingStartResults = linkedMapOf<String, MutableList<(Boolean) -> Unit>>()
        private var running: OutgoingSessionService? = null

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
    private var lastStartId = 0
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
            stopSelf(startId)
            return START_NOT_STICKY
        }
        running = this
        // Commands can arrive after a page closes or a newer engine starts.
        activeSessions.addAll(requestedSessions)
        resolvePendingStarts()
        finishClosedSessions()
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

    private fun finishClosedSessions() {
        activeSessions.retainAll(requestedSessions)
        if (activeSessions.isEmpty()) {
            running = null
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
        stopForegroundCompat()
        super.onDestroy()
    }
}

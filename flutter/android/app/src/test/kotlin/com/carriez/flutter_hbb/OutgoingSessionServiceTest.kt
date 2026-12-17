package com.carriez.flutter_hbb

import android.app.Application
import android.app.Notification
import android.app.NotificationManager
import android.app.Service
import android.content.ComponentName
import android.content.ContextWrapper
import android.content.Intent
import android.net.wifi.WifiManager
import android.os.Build
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadows.ShadowLooper
import org.robolectric.shadows.ShadowPowerManager
import org.robolectric.shadows.ShadowService
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class OutgoingSessionServiceTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private lateinit var service: OutgoingSessionService
    private var startId = 0

    @Before fun create() {
        service = Robolectric.buildService(OutgoingSessionService::class.java).create().get()
    }

    @After fun destroy() = service.onDestroy()

    private fun deliverNextCommand() {
        val intent = checkNotNull(shadowOf(app).nextStartedService)
        service.onStartCommand(intent, 0, ++startId)
    }

    @Test fun startsAcknowledgePromotionAndRunningServiceAddsImmediately() {
        val replies = mutableListOf<Boolean>()
        val reply: (Boolean) -> Unit = {
            assertEquals(2, shadowOf(service).lastForegroundNotificationId)
            replies.add(it)
        }
        OutgoingSessionService.beginSession(app, "e1:a", reply)
        OutgoingSessionService.beginSession(app, "e1:a", reply)
        assertEquals(emptyList<Boolean>(), replies)
        deliverNextCommand()
        assertEquals(listOf(true, true), replies)
        OutgoingSessionService.beginSession(app, "e1:b", reply)
        assertEquals(listOf(true, true, true), replies)
        assertNull(shadowOf(app).nextStartedService)
    }

    @Test fun retiringServiceLeavesTheReplacementStartPending() {
        OutgoingSessionService.beginSession(app, "old") { assertEquals(true, it) }
        deliverNextCommand()
        OutgoingSessionService.endSession(app, "old")
        deliverNextCommand()

        val replies = mutableListOf<Boolean>()
        OutgoingSessionService.beginSession(app, "new", replies::add)
        service.onDestroy()
        assertEquals(emptyList<Boolean>(), replies)

        service = Robolectric.buildService(OutgoingSessionService::class.java).create().get()
        deliverNextCommand()
        assertEquals(listOf(true), replies)
    }

    @Test @Config(sdk = [25, 35])
    fun nullPlatformStartRejectsImmediatelyAndAllowsRetry() {
        val unavailable = object : ContextWrapper(app) {
            override fun startForegroundService(service: Intent): ComponentName? = null
            override fun startService(service: Intent): ComponentName? = null
        }
        val replies = mutableListOf<Boolean>()
        OutgoingSessionService.beginSession(unavailable, "page", replies::add)
        assertEquals(listOf(false), replies)
        OutgoingSessionService.beginSession(app, "page", replies::add)
        deliverNextCommand()
        assertEquals(listOf(false, true), replies)
    }

    @Implements(Service::class)
    class DeniedPromotion : ShadowService() {
        @Implementation(minSdk = 29)
        override fun startForeground(id: Int, notification: Notification, foregroundServiceType: Int) {
            throw SecurityException("Foreground promotion denied")
        }
    }

    @Test @Config(shadows = [DeniedPromotion::class])
    fun failedPromotionRejectsAllWaitersExactlyOnce() {
        val replies = mutableListOf<Boolean>()
        OutgoingSessionService.beginSession(app, "e1:a", replies::add)
        OutgoingSessionService.beginSession(app, "e1:b", replies::add)
        assertEquals(emptyList<Boolean>(), replies)
        deliverNextCommand()
        assertEquals(listOf(false, false), replies)
        deliverNextCommand()
        assertEquals(listOf(false, false), replies)
    }

    @Test fun cancelsBeforePromotionWithoutLosingAnotherEnginesStart() {
        val replies = mutableListOf<Pair<String, Boolean>>()
        fun begin(id: String) {
            OutgoingSessionService.beginSession(app, id) { replies.add(id to it) }
        }
        begin("e1:a")
        begin("e2:b")
        begin("e3:c")
        OutgoingSessionService.endSession(app, "e1:a")
        OutgoingSessionService.endByPrefix(app, "e2:")
        assertEquals(listOf("e1:a" to false, "e2:b" to false), replies)
        repeat(3) { deliverNextCommand() }
        OutgoingSessionService.stopAll(app)
        deliverNextCommand()
        begin("e4:d")
        OutgoingSessionService.stopAll(app)
        assertEquals("e4:d" to false, replies.last())
        deliverNextCommand()
        assertEquals(
            listOf("e1:a" to false, "e2:b" to false, "e3:c" to true, "e4:d" to false),
            replies
        )
        val notifications = checkNotNull(app.getSystemService(NotificationManager::class.java))
        assertEquals(0, notifications.activeNotifications.size)
    }

    @Test fun backgroundTimeoutStopsServiceRemovesNotificationAndReleasesWifiLock() {
        OutgoingSessionService.beginSession(app, "e1:a") { assertTrue(it) }
        deliverNextCommand()
        val wifiLock = checkNotNull(service.activeWifiLockForTest)
        assertTrue(service.isWifiLockHeldForTest)
        assertTrue(wifiLock.isHeld)

        OutgoingSessionService.setAppBackgrounded(app, "e1:", true)

        ShadowLooper.idleMainLooper(29, TimeUnit.SECONDS)
        assertFalse(shadowOf(service).isStoppedBySelf)
        assertTrue(service.isWifiLockHeldForTest)

        ShadowLooper.idleMainLooper(1, TimeUnit.SECONDS)
        assertTrue(shadowOf(service).isStoppedBySelf)
        assertTrue(shadowOf(service).isForegroundStopped)
        assertFalse(service.isWifiLockHeldForTest)
        assertFalse(wifiLock.isHeld)
        val notifications = checkNotNull(app.getSystemService(NotificationManager::class.java))
        assertEquals(0, notifications.activeNotifications.size)
    }

    @Test fun replacementAt29SecondsGetsItsOwnBackgroundDeadline() {
        OutgoingSessionService.beginSession(app, "e1:a") { assertTrue(it) }
        deliverNextCommand()
        OutgoingSessionService.setAppBackgrounded(app, "e1:", true)
        ShadowLooper.idleMainLooper(29, TimeUnit.SECONDS)
        OutgoingSessionService.beginSession(app, "e1:b") { assertTrue(it) }
        ShadowLooper.idleMainLooper(1, TimeUnit.SECONDS)
        assertEquals(listOf("a"), OutgoingSessionService.consumeExpiredSessions("e1:"))
        assertTrue(service.isWifiLockHeldForTest)
        // A repeated background notification must not extend B's deadline.
        OutgoingSessionService.setAppBackgrounded(app, "e1:", true)
        ShadowLooper.idleMainLooper(28, TimeUnit.SECONDS)
        assertFalse(shadowOf(service).isStoppedBySelf)
        ShadowLooper.idleMainLooper(1, TimeUnit.SECONDS)
        assertEquals(listOf("b"), OutgoingSessionService.consumeExpiredSessions("e1:"))
        assertTrue(shadowOf(service).isStoppedBySelf)
        assertFalse(service.isWifiLockHeldForTest)
    }

    @Test fun samePeerHandoffAtNineSecondsInheritsScreenOffDeadline() {
        OutgoingSessionService.beginSession(app, "e1:old") { assertTrue(it) }
        deliverNextCommand()
        OutgoingSessionService.setAppBackgrounded(app, "e1:", true)
        app.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF))
        ShadowLooper.idleMainLooper()
        ShadowLooper.idleMainLooper(9, TimeUnit.SECONDS)
        OutgoingSessionService.beginSession(app, "e1:new") { assertTrue(it) }
        OutgoingSessionService.endSession(app, "e1:old", "e1:new")
        deliverNextCommand()
        assertTrue(service.isWifiLockHeldForTest)
        ShadowLooper.idleMainLooper(1, TimeUnit.SECONDS)
        assertEquals(listOf("new"), OutgoingSessionService.consumeExpiredSessions("e1:"))
        assertFalse(service.isWifiLockHeldForTest)
    }

    @Test fun endingLastBackgroundSessionLeavesNextForegroundSessionUnarmed() {
        OutgoingSessionService.beginSession(app, "e1:old") { assertTrue(it) }
        deliverNextCommand()
        OutgoingSessionService.setAppBackgrounded(app, "e1:", true)
        OutgoingSessionService.endSession(app, "e1:old")
        deliverNextCommand()

        // No page observed the intervening foreground transition.
        OutgoingSessionService.beginSession(app, "e1:new") { assertTrue(it) }
        deliverNextCommand()
        assertFalse(ShadowPowerManager.getLatestWakeLock()?.isHeld == true)
        ShadowLooper.idleMainLooper(31, TimeUnit.SECONDS)
        assertTrue(OutgoingSessionService.consumeExpiredSessions("e1:").isEmpty())
        assertTrue(service.isWifiLockHeldForTest)
    }

    @Test fun retryOfExpiredPendingStartIsRejectedUntilExpiryIsConsumed() {
        val replies = mutableListOf<Boolean>()
        OutgoingSessionService.beginSession(app, "e1:pending", replies::add)
        OutgoingSessionService.setAppBackgrounded(app, "e1:", true)
        ShadowLooper.idleMainLooper(30, TimeUnit.SECONDS)
        assertTrue(replies.isEmpty())
        deliverNextCommand()
        assertEquals(listOf(false), replies)
        OutgoingSessionService.beginSession(app, "e1:pending", replies::add)
        assertEquals(listOf(false, false), replies)
        assertNull(shadowOf(app).nextStartedService)
        assertEquals(listOf("pending"), OutgoingSessionService.consumeExpiredSessions("e1:"))
        assertTrue(OutgoingSessionService.consumeExpiredSessions("e1:").isEmpty())

        OutgoingSessionService.beginSession(app, "e1:fresh") { assertTrue(it) }
        deliverNextCommand()
        ShadowLooper.idleMainLooper(31, TimeUnit.SECONDS)
        assertTrue(OutgoingSessionService.consumeExpiredSessions("e1:").isEmpty())
        assertTrue(service.isWifiLockHeldForTest)
    }

    @Test fun returningToForegroundBeforeTimeoutCancelsShutdown() {
        OutgoingSessionService.beginSession(app, "e1:a") { assertTrue(it) }
        deliverNextCommand()
        assertTrue(service.isWifiLockHeldForTest)

        OutgoingSessionService.setAppBackgrounded(app, "e1:", true)
        val watchdogLock = checkNotNull(ShadowPowerManager.getLatestWakeLock())
        ShadowLooper.idleMainLooper(15, TimeUnit.SECONDS)
        assertFalse(shadowOf(service).isStoppedBySelf)
        assertTrue(watchdogLock.isHeld)

        OutgoingSessionService.setAppBackgrounded(app, "e1:", false)
        assertFalse(watchdogLock.isHeld)
        assertNull(shadowOf(app).nextStartedService)
        ShadowLooper.idleMainLooper(60, TimeUnit.SECONDS)
        assertFalse(shadowOf(service).isStoppedBySelf)
        assertTrue(service.isWifiLockHeldForTest)
    }

    @Test fun screenOffCapsBackgroundKeepaliveToTenSeconds() {
        OutgoingSessionService.beginSession(app, "e1:a") { assertTrue(it) }
        deliverNextCommand()
        val wifiLock = checkNotNull(service.activeWifiLockForTest)
        assertTrue(wifiLock.isHeld)

        OutgoingSessionService.setAppBackgrounded(
            app,
            "e1:",
            true,
            OutgoingSessionService.DEFAULT_BACKGROUND_TIMEOUT_MS
        )

        app.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF))
        ShadowLooper.idleMainLooper()

        ShadowLooper.idleMainLooper(9, TimeUnit.SECONDS)
        assertFalse(shadowOf(service).isStoppedBySelf)
        assertTrue(wifiLock.isHeld)

        ShadowLooper.idleMainLooper(1, TimeUnit.SECONDS)
        assertTrue(shadowOf(service).isStoppedBySelf)
        assertTrue(shadowOf(service).isForegroundStopped)
        assertFalse(service.isWifiLockHeldForTest)
        assertFalse(wifiLock.isHeld)
        val notifications = checkNotNull(app.getSystemService(NotificationManager::class.java))
        assertEquals(0, notifications.activeNotifications.size)
    }

    @Test fun screenOffWatchdogKeepsCpuAwakeUntilExpiryAndReleasesBothLocks() {
        OutgoingSessionService.beginSession(app, "e1:a") { assertTrue(it) }
        deliverNextCommand()
        OutgoingSessionService.setAppBackgrounded(app, "e1:", true)
        app.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF))
        ShadowLooper.idleMainLooper()
        val wakeLock = checkNotNull(ShadowPowerManager.getLatestWakeLock())
        val wifiLock = checkNotNull(service.activeWifiLockForTest)
        // A held partial lock prevents deep sleep. Advance the running looper
        // with the screen still off and inspect the actual lock instances.
        ShadowLooper.idleMainLooper(9, TimeUnit.SECONDS)
        assertTrue(wakeLock.isHeld)
        assertTrue(wifiLock.isHeld)
        ShadowLooper.idleMainLooper(1, TimeUnit.SECONDS)
        assertFalse(wakeLock.isHeld)
        assertFalse(wifiLock.isHeld)
        assertEquals(listOf("a"), OutgoingSessionService.consumeExpiredSessions("e1:"))
        assertTrue(OutgoingSessionService.consumeExpiredSessions("e1:").isEmpty())
        assertTrue(shadowOf(service).isForegroundStopped)
        assertFalse(service.isWifiLockHeldForTest)
    }

    @Test fun backgroundEngineExpiryPreservesVisibleEngineAndItsService() {
        OutgoingSessionService.beginSession(app, "e1:a") { assertTrue(it) }
        deliverNextCommand()
        OutgoingSessionService.beginSession(app, "e2:b") { assertTrue(it) }
        OutgoingSessionService.setAppBackgrounded(app, "e2:", true)
        OutgoingSessionService.setAppBackgrounded(app, "e1:", false)
        ShadowLooper.idleMainLooper(30, TimeUnit.SECONDS)
        assertTrue(OutgoingSessionService.consumeExpiredSessions("e1:").isEmpty())
        assertEquals(listOf("b"), OutgoingSessionService.consumeExpiredSessions("e2:"))
        assertFalse(shadowOf(service).isStoppedBySelf)
        assertFalse(shadowOf(service).isForegroundStopped)
        assertTrue(service.isWifiLockHeldForTest)
        OutgoingSessionService.endSession(app, "e1:a")
        deliverNextCommand()
        assertTrue(shadowOf(service).isStoppedBySelf)
        assertFalse(service.isWifiLockHeldForTest)
    }

    @Suppress("DEPRECATION")
    @Test @Config(sdk = [29, 33, 34])
    fun wifiLockMatchesScreenOffSupportAndReleasesReplacedLocks() {
        OutgoingSessionService.beginSession(app, "e1:a") { assertTrue(it) }
        deliverNextCommand()
        val foreground = checkNotNull(service.activeWifiLockForTest)
        assertEquals(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, service.wifiLockMode)
        app.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF))
        ShadowLooper.idleMainLooper()
        val background = checkNotNull(service.activeWifiLockForTest)
        assertTrue(background.isHeld)
        val mappedToLowLatency = Build.VERSION.SDK_INT >= 34
        val expected = if (mappedToLowLatency) WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            else WifiManager.WIFI_MODE_FULL_HIGH_PERF
        assertEquals(expected, service.wifiLockMode)
        assertEquals(mappedToLowLatency, foreground.isHeld)
        OutgoingSessionService.setAppBackgrounded(app, "e1:", false)
        assertEquals(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, service.wifiLockMode)
        assertEquals(mappedToLowLatency, background.isHeld)
        OutgoingSessionService.endSession(app, "e1:a")
        deliverNextCommand()
        assertFalse(background.isHeld)
        assertFalse(service.isWifiLockHeldForTest)
    }

    @Test fun screenOffDoesNotExtendShorterRemainingTimeout() {
        OutgoingSessionService.beginSession(app, "e1:a") { assertTrue(it) }
        deliverNextCommand()

        OutgoingSessionService.setAppBackgrounded(
            app,
            "e1:",
            true,
            OutgoingSessionService.DEFAULT_BACKGROUND_TIMEOUT_MS
        )
        ShadowLooper.idleMainLooper(25, TimeUnit.SECONDS)
        assertFalse(shadowOf(service).isStoppedBySelf)

        app.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF))
        ShadowLooper.idleMainLooper()

        ShadowLooper.idleMainLooper(5, TimeUnit.SECONDS)
        assertTrue(shadowOf(service).isStoppedBySelf)
        assertFalse(service.isWifiLockHeldForTest)
    }

    @Test fun extendedBackgroundTimeoutHonorsMinutes3UpToContinuousCap() {
        OutgoingSessionService.beginSession(app, "e1:ext") { assertTrue(it) }
        deliverNextCommand()

        // 3 minutes (MobileKeepaliveMode.minutes3) must stay alive past 30s and expire at 180s.
        OutgoingSessionService.setAppBackgrounded(app, "e1:", true, 180_000L)
        ShadowLooper.idleMainLooper(179, TimeUnit.SECONDS)
        assertFalse(shadowOf(service).isStoppedBySelf)
        assertTrue(service.isWifiLockHeldForTest)
        assertTrue(OutgoingSessionService.consumeExpiredSessions("e1:").isEmpty())

        ShadowLooper.idleMainLooper(1, TimeUnit.SECONDS)
        assertTrue(shadowOf(service).isStoppedBySelf)
        assertEquals(listOf("ext"), OutgoingSessionService.consumeExpiredSessions("e1:"))
    }
}

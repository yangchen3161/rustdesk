package com.carriez.flutter_hbb

import android.app.Application
import android.app.Notification
import android.app.NotificationManager
import android.app.Service
import android.content.ComponentName
import android.content.ContextWrapper
import android.content.Intent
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

        OutgoingSessionService.setAppBackgrounded(app, true)
        deliverNextCommand()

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

    @Test fun returningToForegroundBeforeTimeoutCancelsShutdown() {
        OutgoingSessionService.beginSession(app, "e1:a") { assertTrue(it) }
        deliverNextCommand()
        assertTrue(service.isWifiLockHeldForTest)

        OutgoingSessionService.setAppBackgrounded(app, true)
        deliverNextCommand()
        ShadowLooper.idleMainLooper(15, TimeUnit.SECONDS)
        assertFalse(shadowOf(service).isStoppedBySelf)

        OutgoingSessionService.setAppBackgrounded(app, false)
        deliverNextCommand()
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
            true,
            OutgoingSessionService.DEFAULT_BACKGROUND_TIMEOUT_MS
        )
        deliverNextCommand()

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

    @Test fun screenOffDoesNotExtendShorterRemainingTimeout() {
        OutgoingSessionService.beginSession(app, "e1:a") { assertTrue(it) }
        deliverNextCommand()

        OutgoingSessionService.setAppBackgrounded(
            app,
            true,
            OutgoingSessionService.DEFAULT_BACKGROUND_TIMEOUT_MS
        )
        deliverNextCommand()
        ShadowLooper.idleMainLooper(25, TimeUnit.SECONDS)
        assertFalse(shadowOf(service).isStoppedBySelf)

        app.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF))
        ShadowLooper.idleMainLooper()

        ShadowLooper.idleMainLooper(5, TimeUnit.SECONDS)
        assertTrue(shadowOf(service).isStoppedBySelf)
        assertFalse(service.isWifiLockHeldForTest)
    }
}

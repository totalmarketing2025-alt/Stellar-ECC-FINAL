package ecc.stellar.app

import android.app.Activity
import android.app.ActivityOptions
import android.app.PendingIntent
import android.app.Instrumentation
import android.app.NotificationManager
import android.content.Intent
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import androidx.test.platform.app.InstrumentationRegistry
import ecc.stellar.app.calls.StellarCallManager
import ecc.stellar.app.calls.StellarIncomingCallActivity
import ecc.stellar.app.calls.StellarIncomingCallNotification
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** Exercise real CallStyle PendingIntents. Intercept MainActivity before any network or media starts. */
class IncomingNotificationTest {
    private val inst = InstrumentationRegistry.getInstrumentation()
    private val app = inst.targetContext
    private val actions = LinkedBlockingQueue<Intent>()

    private fun buttons(root: View): List<Button> = when (root) {
        is Button -> listOf(root)
        is ViewGroup -> (0 until root.childCount).flatMap { buttons(root.getChildAt(it)) }
        else -> emptyList()
    }

    // The test process sends these intents in place of Android SystemUI.
    private fun tap(target: PendingIntent) {
        val options = ActivityOptions.makeBasic()
        if (android.os.Build.VERSION.SDK_INT >= 34) {
            options.setPendingIntentBackgroundActivityStartMode(
                ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED)
        }
        target.send(app, 0, null, null, null, null, options.toBundle())
    }

    @Test fun voiceAnswerFromCard() = exercise("voice", "answer", true)
    @Test fun videoRejectFromCard() = exercise("video", "reject", true)
    @Test fun videoAnswerFromScreen() = exercise("video", "answer", false)
    @Test fun voiceRejectFromScreen() = exercise("voice", "reject", false)

    private fun exercise(kind: String, action: String, fromCard: Boolean) {
        val id = java.util.UUID.randomUUID().toString().replace("-", "")
        val monitor = object : Instrumentation.ActivityMonitor() {
            override fun onStartActivity(intent: Intent): Instrumentation.ActivityResult? {
                if (intent.component?.className != MainActivity::class.java.name) return null
                actions.offer(Intent(intent))
                return Instrumentation.ActivityResult(Activity.RESULT_CANCELED, null)
            }
        }
        inst.addMonitor(monitor)
        val screen = Intent(app, StellarIncomingCallActivity::class.java).apply {
            this.action = StellarIncomingCallActivity.ACTION_INCOMING
            addFlags(StellarIncomingCallActivity.LAUNCH_FLAGS)
            data = android.net.Uri.parse("stellar-call://incoming/$id")
            putExtra(StellarCallManager.EXTRA_CALL_ID, id)
            putExtra(StellarCallManager.EXTRA_REMOTE_NICKNAME, "fixture")
            putExtra(StellarCallManager.EXTRA_CALL_KIND, kind)
            putExtra(StellarCallManager.EXTRA_CHAT_ID, "chat")
            putExtra(StellarIncomingCallActivity.EXTRA_EXPIRES, SystemClock.elapsedRealtime() + 45000)
        }
        val incoming = inst.addMonitor(StellarIncomingCallActivity::class.java.name, null, false)
        app.startActivity(screen)
        val activity = checkNotNull(inst.waitForMonitorWithTimeout(incoming, 8000)) {
            "The incoming call activity did not open"
        }
        inst.waitForIdleSync()
        try {
            inst.runOnMainSync {
                val begin = StellarCallManager::class.java.getDeclaredMethod("beginRing",
                    android.content.Context::class.java, String::class.java, Long::class.javaPrimitiveType)
                begin.isAccessible = true
                assertEquals(true, begin.invoke(StellarCallManager, app, id, 45000L))
                StellarIncomingCallNotification.show(app, id, "fixture", kind, "chat")
            }
            val manager = app.getSystemService(NotificationManager::class.java)
            val limit = SystemClock.elapsedRealtime() + 5000
            while (manager.activeNotifications.none { it.tag == "stellar.call.$id" } &&
                SystemClock.elapsedRealtime() < limit) SystemClock.sleep(100)
            val card = manager.activeNotifications.single { it.tag == "stellar.call.$id" }.notification
            assertEquals(2, card.actions.size)
            tap(card.contentIntent)
            val until = SystemClock.elapsedRealtime() + 4000
            while (activity.intent.getLongExtra(StellarIncomingCallActivity.EXTRA_EXPIRES, 0L) ==
                screen.getLongExtra(StellarIncomingCallActivity.EXTRA_EXPIRES, 0L) &&
                SystemClock.elapsedRealtime() < until) SystemClock.sleep(100)
            inst.waitForIdleSync()
            assertTrue(actions.isEmpty())
            assertFalse(activity.isFinishing)
            assertEquals(id, activity.intent.getStringExtra(StellarCallManager.EXTRA_CALL_ID))
            assertNotEquals(screen.getLongExtra(StellarIncomingCallActivity.EXTRA_EXPIRES, 0L),
                activity.intent.getLongExtra(StellarIncomingCallActivity.EXTRA_EXPIRES, 0L))
            if (fromCard) {
                tap(card.actions[if (action == "answer") 1 else 0].actionIntent)
            } else {
                inst.runOnMainSync {
                    val controls = buttons(activity.window.decorView)
                    assertEquals(2, controls.size)
                    controls[if (action == "answer") 0 else 1].performClick()
                }
            }
            val forwarded = checkNotNull(actions.poll(5, TimeUnit.SECONDS)) { "No action delivered" }
            assertEquals(action, forwarded.getStringExtra("callAction"))
            assertEquals(id, forwarded.getStringExtra(StellarCallManager.EXTRA_CALL_ID))
            assertEquals(kind, forwarded.getStringExtra(StellarCallManager.EXTRA_CALL_KIND))
            assertEquals("fixture", forwarded.getStringExtra(StellarCallManager.EXTRA_REMOTE_NICKNAME))
            assertEquals("chat", forwarded.getStringExtra(StellarCallManager.EXTRA_CHAT_ID))
            inst.waitForIdleSync()
            assertTrue(actions.isEmpty())
        } finally {
            inst.removeMonitor(monitor)
            inst.runOnMainSync {
                StellarCallManager.silence(app, id)
                activity.finish()
            }
        }
    }
}

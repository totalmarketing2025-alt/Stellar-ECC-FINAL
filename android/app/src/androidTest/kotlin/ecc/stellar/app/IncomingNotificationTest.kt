package ecc.stellar.app

import android.app.Activity
import android.app.ActivityOptions
import android.app.Instrumentation
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Person
import android.content.Intent
import android.os.Build
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.Button
import androidx.test.platform.app.InstrumentationRegistry
import ecc.stellar.app.calls.StellarCallManager
import ecc.stellar.app.calls.StellarIncomingCallActivity
import ecc.stellar.app.calls.StellarIncomingCallNotification
import org.junit.Assert.*
import org.junit.Test
import java.util.UUID
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** Exercise real CallStyle PendingIntents. Intercept MainActivity before any network or media starts. */
class IncomingNotificationTest {
    private val inst = InstrumentationRegistry.getInstrumentation()
    private val app = inst.targetContext
    private val actions = LinkedBlockingQueue<Intent>()
    private val caller = "Fixture-Caller-71"
    private val chat = "fixture-chat-872"

    private enum class Surface { CARD, SCREEN, PUBLIC_CARD }

    private fun buttons(root: View): List<Button> = when (root) {
        is Button -> listOf(root)
        is ViewGroup -> (0 until root.childCount).flatMap { buttons(root.getChildAt(it)) }
        else -> emptyList()
    }

    // The test process sends these intents in place of Android SystemUI.
    private fun tap(target: PendingIntent) {
        val options = ActivityOptions.makeBasic()
        if (Build.VERSION.SDK_INT >= 34) {
            options.setPendingIntentBackgroundActivityStartMode(
                ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED)
        }
        target.send(app, 0, null, null, null, null, options.toBundle())
    }

    private fun verifyPublicCard(card: Notification, id: String): Notification {
        assertEquals(Notification.VISIBILITY_PRIVATE, card.visibility)
        val redacted = checkNotNull(card.publicVersion) { "Missing public call notification" }
        val appName = app.getString(R.string.app_name)
        assertEquals(Notification.CATEGORY_CALL, redacted.category)
        if (Build.VERSION.SDK_INT >= 33) {
            fun person(n: Notification) =
                checkNotNull(n.extras.getParcelable(Notification.EXTRA_CALL_PERSON, Person::class.java))
            assertEquals(caller, person(card).name.toString())
            val displayed = person(redacted)
            assertEquals(appName, displayed.name.toString())
            assertNull(displayed.uri)
            assertNull(displayed.key)
        }
        // Check the notification users see, not the private routing extras
        // inside an immutable intent that must still reach the correct call.
        val visible = listOf(
            Notification.EXTRA_TITLE, Notification.EXTRA_TEXT, Notification.EXTRA_SUB_TEXT,
            Notification.EXTRA_BIG_TEXT, Notification.EXTRA_TITLE_BIG, Notification.EXTRA_SUMMARY_TEXT
        ).mapNotNull { redacted.extras.getCharSequence(it) } +
            redacted.actions.map { it.title } + listOfNotNull(redacted.tickerText)
        for (text in visible) {
            for (value in listOf(caller, chat, id)) {
                assertFalse("Private field on public call card", text.contains(value))
            }
        }
        for (version in listOf(card, redacted)) {
            assertEquals(2, version.actions.size)
            val targets = listOf(checkNotNull(version.contentIntent)) +
                version.actions.map { checkNotNull(it.actionIntent) }
            assertEquals(3, targets.distinct().size)
            for (target in targets) {
                assertEquals(app.packageName, target.creatorPackage)
                if (Build.VERSION.SDK_INT >= 31) {
                    assertTrue(target.isImmutable)
                    assertTrue(target.isActivity)
                }
            }
        }
        return redacted
    }

    @Test fun voiceAnswerFromCard() = exercise("voice", "answer", Surface.CARD)
    @Test fun videoRejectFromCard() = exercise("video", "reject", Surface.CARD)
    @Test fun videoAnswerFromScreen() = exercise("video", "answer", Surface.SCREEN)
    @Test fun voiceRejectFromScreen() = exercise("voice", "reject", Surface.SCREEN)
    @Test fun publicVideoAnswer() = exercise("video", "answer", Surface.PUBLIC_CARD)
    @Test fun publicVoiceReject() = exercise("voice", "reject", Surface.PUBLIC_CARD)

    private fun exercise(kind: String, action: String, surface: Surface) {
        val id = UUID.randomUUID().toString().replace("-", "")
        val monitor = object : Instrumentation.ActivityMonitor() {
            override fun onStartActivity(intent: Intent): Instrumentation.ActivityResult? {
                if (intent.component?.className != MainActivity::class.java.name) return null
                actions.offer(Intent(intent))
                return Instrumentation.ActivityResult(Activity.RESULT_CANCELED, null)
            }
        }
        val screen = Intent(app, StellarIncomingCallActivity::class.java).apply {
            this.action = StellarIncomingCallActivity.ACTION_INCOMING
            addFlags(StellarIncomingCallActivity.LAUNCH_FLAGS)
            data = android.net.Uri.parse("stellar-call://incoming/$id")
            putExtra(StellarCallManager.EXTRA_CALL_ID, id)
            putExtra(StellarCallManager.EXTRA_REMOTE_NICKNAME, caller)
            putExtra(StellarCallManager.EXTRA_CALL_KIND, kind)
            putExtra(StellarCallManager.EXTRA_CHAT_ID, chat)
            putExtra(StellarIncomingCallActivity.EXTRA_EXPIRES, SystemClock.elapsedRealtime() + 45000)
            putExtra("test.initialScreen", true)
        }
        var opened: Activity? = null
        inst.addMonitor(monitor)
        val incoming = inst.addMonitor(StellarIncomingCallActivity::class.java.name, null, false)
        try {
            app.startActivity(screen)
            val activity = checkNotNull(inst.waitForMonitorWithTimeout(incoming, 8000)) {
                "The incoming call activity did not open"
            }
            opened = activity
            inst.waitForIdleSync()
            inst.runOnMainSync {
                assertTrue(activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
                val begin = StellarCallManager::class.java.getDeclaredMethod("beginRing",
                    android.content.Context::class.java, String::class.java, Long::class.javaPrimitiveType)
                begin.isAccessible = true
                assertEquals(true, begin.invoke(StellarCallManager, app, id, 45000L))
                StellarIncomingCallNotification.show(app, id, caller, kind, chat)
            }
            val manager = checkNotNull(app.getSystemService(NotificationManager::class.java))
            val limit = SystemClock.elapsedRealtime() + 5000
            fun current() = manager.activeNotifications.singleOrNull { it.tag == "stellar.call.$id" }
            while (current() == null && SystemClock.elapsedRealtime() < limit) SystemClock.sleep(100)
            val card = checkNotNull(current()) { "Call card did not appear" }.notification
            val publicCard = verifyPublicCard(card, id)
            val selected = if (surface == Surface.PUBLIC_CARD) publicCard else card
            tap(checkNotNull(selected.contentIntent))
            val until = SystemClock.elapsedRealtime() + 4000
            while (activity.intent.hasExtra("test.initialScreen") &&
                SystemClock.elapsedRealtime() < until) SystemClock.sleep(100)
            inst.waitForIdleSync()
            assertTrue(actions.isEmpty())
            assertFalse(activity.isFinishing)
            assertEquals(id, activity.intent.getStringExtra(StellarCallManager.EXTRA_CALL_ID))
            assertFalse(activity.intent.hasExtra("test.initialScreen"))
            if (surface != Surface.SCREEN) {
                tap(checkNotNull(selected.actions[if (action == "answer") 1 else 0].actionIntent))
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
            assertEquals(caller, forwarded.getStringExtra(StellarCallManager.EXTRA_REMOTE_NICKNAME))
            assertEquals(chat, forwarded.getStringExtra(StellarCallManager.EXTRA_CHAT_ID))
            inst.waitForIdleSync()
            assertTrue(actions.isEmpty())
            val dismissBy = SystemClock.elapsedRealtime() + 3000
            while (current() != null && SystemClock.elapsedRealtime() < dismissBy) SystemClock.sleep(100)
            assertNull("Call notification remained active after action", current())
        } finally {
            try {
                inst.runOnMainSync {
                    StellarCallManager.silence(app, id)
                    opened?.finish()
                }
                inst.waitForIdleSync()
            } finally {
                inst.removeMonitor(incoming)
                inst.removeMonitor(monitor)
            }
        }
    }
}

package ecc.stellar.app.calls

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Color
import android.graphics.Typeface
import android.os.Bundle
import android.os.Build
import android.view.Gravity
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import ecc.stellar.app.R

class StellarIncomingCallActivity : Activity() {

    private var displayedIncomingCallId: String? = null
    private var updateCallerLabel: (() -> Unit)? = null
    private var callEndedReceiverRegistered = false
    private val expiryHandler = android.os.Handler(android.os.Looper.getMainLooper())
    private val closeExpired = Runnable { finish() }

    private val callEndedReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action != ACTION_CALL_ENDED) return
            val endedCallId = intent.getStringExtra(StellarCallManager.EXTRA_CALL_ID)
            if (endedCallId == displayedIncomingCallId) finish()
        }
    }

    private fun observeIncomingCallEnd(callId: String) {
        displayedIncomingCallId = callId
        if (callEndedReceiverRegistered) return
        val filter = IntentFilter(ACTION_CALL_ENDED)
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(callEndedReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("DEPRECATION")
            registerReceiver(callEndedReceiver, filter)
        }
        callEndedReceiverRegistered = true
    }

    override fun onDestroy() {
        expiryHandler.removeCallbacks(closeExpired)
        if (callEndedReceiverRegistered) {
            unregisterReceiver(callEndedReceiver)
            callEndedReceiverRegistered = false
        }
        super.onDestroy()
    }

    /** Keep the lock-screen incoming-call UI edge-to-edge and immersive. */
    private fun applyImmersiveMode() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.insetsController?.let { controller ->
                controller.hide(
                    android.view.WindowInsets.Type.statusBars() or
                        android.view.WindowInsets.Type.navigationBars()
                )
                controller.systemBarsBehavior =
                    android.view.WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = (
                android.view.View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY or
                    android.view.View.SYSTEM_UI_FLAG_FULLSCREEN or
                    android.view.View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or
                    android.view.View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
                    android.view.View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or
                    android.view.View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                )
        }
    }

    override fun onResume() {
        super.onResume()
        updateCallerLabel?.invoke()
        applyImmersiveMode()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            updateCallerLabel?.invoke()
            applyImmersiveMode()
        }
    }

    companion object {
        const val LAUNCH_FLAGS = Intent.FLAG_ACTIVITY_NEW_TASK or
            Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
        const val EXTRA_EXPIRES = "stellar.call.expiresElapsed"
        const val ACTION_INCOMING = "ecc.stellar.app.calls.INCOMING"
        const val ACTION_ANSWER = "ecc.stellar.app.calls.ANSWER"
        const val ACTION_REJECT = "ecc.stellar.app.calls.REJECT"
        const val ACTION_END = "ecc.stellar.app.calls.END"
        const val ACTION_CALL_ENDED = "ecc.stellar.app.calls.CALL_ENDED"

        fun launchAction(
            context: Context,
            action: String,
            callId: String,
            remoteNickname: String,
            kind: String,
            chatId: String? = null,
        ) {
            val intent = Intent(
                context,
                StellarIncomingCallActivity::class.java
            ).apply {
                this.action = when (action) {
                    "answer" -> ACTION_ANSWER
                    "reject" -> ACTION_REJECT
                    "end" -> ACTION_END
                    else -> action
                }
                putExtra(StellarCallManager.EXTRA_CALL_ID, callId)
                putExtra(
                    StellarCallManager.EXTRA_REMOTE_NICKNAME,
                    remoteNickname
                )
                putExtra(
                    StellarCallManager.EXTRA_CALL_KIND,
                    kind
                )
                if (!chatId.isNullOrBlank()) {
                    putExtra(StellarCallManager.EXTRA_CHAT_ID, chatId)
                }
                addFlags(LAUNCH_FLAGS)
            }

            context.startActivity(intent)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)

        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(android.view.WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                android.view.WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON)
        }
        handleCallIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleCallIntent(intent)
    }

    private fun handleCallIntent(intent: Intent) {
        if (isFinishing) return
        val callId = intent.getStringExtra(
            StellarCallManager.EXTRA_CALL_ID
        ).orEmpty()

        val remote = intent.getStringExtra(
            StellarCallManager.EXTRA_REMOTE_NICKNAME
        ).orEmpty()

        val kind = intent.getStringExtra(
            StellarCallManager.EXTRA_CALL_KIND
        ) ?: "voice"

        val chatId = intent.getStringExtra(
            StellarCallManager.EXTRA_CHAT_ID
        )

        val action = intent.action

        val expiry = intent.getLongExtra(EXTRA_EXPIRES, 0L)
        val remaining = expiry - android.os.SystemClock.elapsedRealtime()
        // Notification actions carry their original deadline. Telecom can
        // also forward its own already-accepted action without that extra.
        if (callId.isBlank() || remote.isBlank() ||
            (kind != "voice" && kind != "video") ||
            (expiry != 0L && (remaining <= 0L || StellarCallManager.silenced(callId)))) {
            if (displayedIncomingCallId == null || displayedIncomingCallId == callId) finish()
            return
        }
        setIntent(intent)
        expiryHandler.removeCallbacks(closeExpired)
        if (remaining > 0L) expiryHandler.postDelayed(closeExpired, remaining)

        when (action) {
            ACTION_ANSWER -> {
                // Answer is an explicit call action. The incoming-call route
                // is allowed while locked; private app screens still require PIN.
                forwardAction("answer", callId, remote, kind, chatId)
                return
            }

            ACTION_REJECT -> {
                // Declining is an explicit action and must reach Flutter even
                // while the app is PIN-locked. Only Answer opens the call UI.
                forwardAction("reject", callId, remote, kind, chatId)
                return
            }

            ACTION_END -> {
                forwardAction("end", callId, remote, kind, chatId)
                return
            }

            ACTION_INCOMING -> {
                showIncomingCall(callId, remote, kind, chatId)
                return
            }

            else -> finish()
        }
    }

    private fun showIncomingCall(
        callId: String,
        remote: String,
        kind: String,
        chatId: String?,
    ) {
        observeIncomingCallEnd(callId)
        val blue = Color.rgb(74, 124, 255)
        val purple = Color.rgb(139, 92, 246)
        val success = Color.rgb(52, 211, 153)
        val danger = Color.rgb(248, 113, 113)
        val secondary = Color.rgb(139, 143, 163)

        fun dp(value: Int): Int =
            (value * resources.displayMetrics.density).toInt()

        val root = android.widget.FrameLayout(this)

        val wallpaper = android.widget.ImageView(this).apply {
            setImageResource(R.drawable.chat_background)
            scaleType = android.widget.ImageView.ScaleType.CENTER_CROP
            contentDescription = null
        }

        root.addView(
            wallpaper,
            android.widget.FrameLayout.LayoutParams(
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT,
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT
            )
        )

        val overlay = android.view.View(this).apply {
            setBackgroundColor(Color.argb(107, 0, 0, 0))
        }

        root.addView(
            overlay,
            android.widget.FrameLayout.LayoutParams(
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT,
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT
            )
        )

        val content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(20), dp(48), dp(20), dp(32))
        }

        root.addView(
            content,
            android.widget.FrameLayout.LayoutParams(
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT,
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT
            )
        )

        val avatar = TextView(this).apply {
            textSize = 48f
            setTextColor(Color.WHITE)
            typeface = Typeface.DEFAULT_BOLD
            gravity = Gravity.CENTER
            background = android.graphics.drawable.GradientDrawable(
                android.graphics.drawable.GradientDrawable.Orientation.TL_BR,
                intArrayOf(blue, purple)
            ).apply {
                shape = android.graphics.drawable.GradientDrawable.OVAL
            }
            contentDescription = getString(R.string.notification_contact_avatar)
        }

        content.addView(
            avatar,
            LinearLayout.LayoutParams(dp(120), dp(120)).apply {
                bottomMargin = dp(24)
            }
        )

        val title = TextView(this).apply {
            textSize = 22f
            setTextColor(Color.WHITE)
            typeface = Typeface.DEFAULT_BOLD
            gravity = Gravity.CENTER
        }

        // A full-screen Activity isn't redacted by Notification.publicVersion.
        // Suppress both name and initial while the keyguard is showing.
        updateCallerLabel = {
            val keyguard = getSystemService(android.app.KeyguardManager::class.java)
            val label = if (keyguard?.isKeyguardLocked == false) {
                remote.ifBlank { getString(R.string.app_name) }
            } else {
                getString(R.string.app_name)
            }
            title.text = label
            avatar.text = label.trim().firstOrNull()?.uppercaseChar()?.toString() ?: "S"
        }
        updateCallerLabel?.invoke()

        content.addView(
            title,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        )

        val callType = TextView(this).apply {
            text = getString(
                if (kind == "video") {
                    R.string.notification_incoming_video_call
                } else {
                    R.string.notification_incoming_voice_call
                }
            )
            textSize = 16f
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
        }

        content.addView(
            callType,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(8)
            }
        )

        val statusRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
        }

        val lock = TextView(this).apply {
            text = "🔒"
            textSize = 14f
        }

        val status = TextView(this).apply {
            text = getString(R.string.notification_call_ringing)
            textSize = 14f
            setTextColor(secondary)
        }

        statusRow.addView(lock)

        statusRow.addView(
            status,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                leftMargin = dp(6)
            }
        )

        content.addView(
            statusRow,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(12)
            }
        )

        // Push the call controls to the bottom, like the Flutter call screen.
        content.addView(
            android.view.View(this),
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                0,
                1f
            )
        )

        fun createCallButton(
            label: String,
            color: Int,
            action: String,
        ): Button {
            return Button(this).apply {
                text = label
                textSize = 16f
                setTextColor(Color.WHITE)
                typeface = Typeface.DEFAULT_BOLD
                isAllCaps = false
                minHeight = dp(56)
                setPadding(dp(12), dp(8), dp(12), dp(8))
                background = android.graphics.drawable.GradientDrawable().apply {
                    shape = android.graphics.drawable.GradientDrawable.RECTANGLE
                    cornerRadius = dp(32).toFloat()
                    setColor(color)
                }

                setOnClickListener {
                    forwardAction(action, callId, remote, kind, chatId)
                }
            }
        }

        val buttons = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
        }

        val answer = createCallButton("☎  ${getString(R.string.notification_answer)}", success, "answer")
        val reject = createCallButton("✕  ${getString(R.string.notification_decline)}", danger, "reject")

        buttons.addView(
            answer,
            LinearLayout.LayoutParams(0, dp(56), 1f).apply {
                rightMargin = dp(8)
            }
        )

        buttons.addView(
            reject,
            LinearLayout.LayoutParams(0, dp(56), 1f).apply {
                leftMargin = dp(8)
            }
        )

        content.addView(
            buttons,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(56)
            )
        )

        setContentView(root)
        applyImmersiveMode()
    }

    private fun forwardAction(
        action: String,
        callId: String,
        remote: String,
        kind: String,
        chatId: String? = null,
    ) {
        if (isFinishing) return
        val expiry = intent.getLongExtra(EXTRA_EXPIRES, 0L)
        if (expiry != 0L && (android.os.SystemClock.elapsedRealtime() >= expiry ||
                StellarCallManager.silenced(callId))) {
            finish()
            return
        }
        if (action == "answer") {
            StellarCallManager.silence(applicationContext, callId)
        }
        if (action == "reject" || action == "end") {
            // Clear the lock-screen/heads-up card at the tap; Flutter still
            // performs authenticated relay signaling after its PIN unlock.
            StellarCallManager.setCallEnded(applicationContext, callId)
        }

        val launch = Intent(this, ecc.stellar.app.MainActivity::class.java).apply {
            this.action = "ecc.stellar.app.CALL_ACTION"
            putExtra("callAction", action)
            putExtra(StellarCallManager.EXTRA_CALL_ID, callId)
            putExtra(StellarCallManager.EXTRA_REMOTE_NICKNAME, remote)
            putExtra(StellarCallManager.EXTRA_CALL_KIND, kind)
            if (!chatId.isNullOrBlank()) putExtra(StellarCallManager.EXTRA_CHAT_ID, chatId)
            addFlags(LAUNCH_FLAGS)
        }
        startActivity(launch)
        finish()
    }
}

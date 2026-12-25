package ecc.stellar.app.calls

import ecc.stellar.app.BlockedCallers
import ecc.stellar.app.NativeCallWindow
import ecc.stellar.app.StellarCallWake
import ecc.stellar.app.WantedModeWipeState
import android.content.ComponentName
import android.content.Intent
import android.content.Context
import android.net.Uri
import android.os.Bundle
import android.os.Build
import android.telecom.Connection
import android.telecom.DisconnectCause
import android.telecom.ConnectionRequest
import android.telecom.ConnectionService
import android.telecom.PhoneAccount
import android.telecom.PhoneAccountHandle
import android.telecom.TelecomManager
import android.telecom.VideoProfile

object StellarCallManager {
    private val window = ecc.stellar.app.NativeCallWindow()
    private val handler by lazy { android.os.Handler(android.os.Looper.getMainLooper()) }
    private fun now() = android.os.SystemClock.elapsedRealtime()

    // Both a verified live offer and a data-only wake enter through this gate.
    // Neither starts media. Only the authenticated coordinator can negotiate it.
    internal fun present(context: Context, wake: StellarCallWake, sentAt: Long): Long? {
        val id = wake.callId
        if (!Regex("[a-fA-F0-9]{32}").matches(id) ||
            WantedModeWipeState.hasPending(context) ||
            BlockedCallers.contains(context.applicationContext, wake.remote)) return null
        val budget = NativeCallWindow.budget(sentAt, System.currentTimeMillis())
        if (budget == 0L) return 0L
        if (!beginRing(context, id, budget)) {
            return remaining(id).takeIf { it > 0L }?.coerceAtMost(budget)
        }
        try {
            incoming(context, id, wake.remote, wake.kind, wake.chatId)
        } catch (error: Exception) {
            android.util.Log.w("StellarTelecom", "Using incoming notification fallback", error)
            fallback(context, id, wake.remote, wake.kind, wake.chatId)
        }
        return remaining(id)
    }

    internal fun fallback(context: Context, id: String, remote: String, kind: String, chat: String?) {
        if (remaining(id) <= 0L) return
        try {
            StellarIncomingCallNotification.show(context, id, remote, kind, chat)
            StellarCallAudio.startIncomingRingtone(context, id)
        } catch (error: Exception) {
            android.util.Log.w("StellarTelecom", "Incoming fallback unavailable", error)
        }
    }

    private fun beginRing(context: Context, id: String, budget: Long): Boolean {
        if (activeConnections.containsKey(id) || !window.begin(id, now(), budget)) return false
        val app = context.applicationContext
        handler.postDelayed({
            if (!window.suppressed(id, now()) && remaining(id) == 0L) {
                setCallEnded(app, id)
            }
        }, budget)
        return true
    }

    fun remaining(id: String) = window.remaining(id, now())
    fun silenced(id: String) = window.suppressed(id, now())

    fun silence(context: Context, id: String) {
        window.close(id, now())
        pendingIncomingCalls.remove(id)
        StellarCallAudio.stop(id)
        StellarIncomingCallNotification.cancel(context, id)
    }


    const val EXTRA_CALL_ID = "stellar.call.id"
    const val EXTRA_REMOTE_NICKNAME = "stellar.call.remote"
    const val EXTRA_CALL_KIND = "stellar.call.kind"
    const val EXTRA_CHAT_ID = "stellar.call.chat"

    private const val PHONE_ACCOUNT_ID = "stellar_voip"

    private val activeConnections =
        mutableMapOf<String, StellarConnection>()

    private val pendingIncomingCalls =
        mutableSetOf<String>()

    fun registerConnection(
        callId: String,
        connection: StellarConnection
    ) {
        if (callId.isBlank()) return
        activeConnections[callId] = connection
    }

    fun answerIncoming(callId: String): Boolean {
        val connection = activeConnections[callId] ?: return false
        connection.onAnswer()
        return true
    }

    fun rejectIncoming(callId: String): Boolean {
        val connection = activeConnections[callId] ?: return false
        connection.onReject()
        return true
    }

    fun setCallActive(context: Context, callId: String): Boolean {
        silence(context, callId)
        val connection = activeConnections[callId] ?: return false
        StellarCallAudio.stop(callId)
        connection.setActive()
        return true
    }

    fun setCallEnded(context: Context, callId: String): Boolean {
        window.close(callId, now())
        pendingIncomingCalls.remove(callId)
        StellarCallAudio.stop(callId)

        // Always stop native call resources, even if Telecom already
        // removed the connection or WebRTC reports the end more than once.
        StellarCallForegroundService.stopForCall(context, callId)
        StellarIncomingCallNotification.cancel(context, callId)
        context.sendBroadcast(
            Intent(StellarIncomingCallActivity.ACTION_CALL_ENDED).apply {
                setPackage(context.packageName)
                putExtra(EXTRA_CALL_ID, callId)
            }
        )

        val connection = activeConnections.remove(callId) ?: return false
        connection.finishFromFlutter()
        return true
    }

    fun incomingFailed(callId: String) {
        pendingIncomingCalls.remove(callId)
    }

    fun removeConnection(callId: String) {
        window.close(callId, now())
        activeConnections.remove(callId)
        pendingIncomingCalls.remove(callId)
    }

    fun handle(context: Context): PhoneAccountHandle =
        PhoneAccountHandle(
            ComponentName(context, StellarConnectionService::class.java),
            PHONE_ACCOUNT_ID
        )

    fun ensureRegistered(context: Context) {
        val telecom =
            context.getSystemService(Context.TELECOM_SERVICE) as TelecomManager

        val handle = handle(context)

        if (telecom.getPhoneAccount(handle) != null) {
            return
        }

        val account = PhoneAccount.builder(
            handle,
            "Stellar ECC"
        )
            .setCapabilities(PhoneAccount.CAPABILITY_SELF_MANAGED)
            .setSupportedUriSchemes(listOf("stellar"))
            .build()

        telecom.registerPhoneAccount(account)
    }

    private fun incoming(
        context: Context,
        callId: String,
        remoteNickname: String,
        kind: String,
        chatId: String?
    ) {
        if (callId.isBlank() || remoteNickname.isBlank()) return
        if (kind != "voice" && kind != "video") return

        if (pendingIncomingCalls.contains(callId) ||
            activeConnections.containsKey(callId)) {
            return
        }

        pendingIncomingCalls.add(callId)

        try {
            ensureRegistered(context)
        } catch (error: Throwable) {
            pendingIncomingCalls.remove(callId)
            throw error
        }

        val telecom =
            context.getSystemService(Context.TELECOM_SERVICE) as TelecomManager

        val extras = Bundle().apply {
            putString(EXTRA_CALL_ID, callId)
            putString(EXTRA_REMOTE_NICKNAME, remoteNickname)
            putString(EXTRA_CALL_KIND, kind)

            if (!chatId.isNullOrBlank()) {
                putString(EXTRA_CHAT_ID, chatId)
            }

            putInt(
                TelecomManager.EXTRA_INCOMING_VIDEO_STATE,
                if (kind == "video") {
                    VideoProfile.STATE_BIDIRECTIONAL
                } else {
                    VideoProfile.STATE_AUDIO_ONLY
                }
            )
        }

        val address = Uri.parse("stellar:$callId")

        try {
            telecom.addNewIncomingCall(
                handle(context),
                Bundle().apply {
                    putParcelable(
                        TelecomManager.EXTRA_INCOMING_CALL_ADDRESS,
                        address
                    )
                    putBundle(TelecomManager.EXTRA_INCOMING_CALL_EXTRAS, extras)
                }
            )
        } catch (error: Throwable) {
            pendingIncomingCalls.remove(callId)
            throw error
        }
    }
}

class StellarConnectionService : ConnectionService() {

    override fun onCreate() {
        super.onCreate()
        StellarCallManager.ensureRegistered(this)
    }

    override fun onCreateIncomingConnectionFailed(
        phoneAccount: PhoneAccountHandle,
        request: ConnectionRequest
    ) {
        super.onCreateIncomingConnectionFailed(phoneAccount, request)
        val requestExtras = request.extras ?: Bundle()
        val nestedExtras = requestExtras.getBundle(
            TelecomManager.EXTRA_INCOMING_CALL_EXTRAS
        )
        val extras =
            if (nestedExtras?.containsKey(StellarCallManager.EXTRA_CALL_ID) == true) {
                nestedExtras
            } else {
                requestExtras
            }
        val callId = extras.getString(
            StellarCallManager.EXTRA_CALL_ID
        ).orEmpty()
        val remote = extras.getString(
            StellarCallManager.EXTRA_REMOTE_NICKNAME
        ).orEmpty()
        val kind = extras.getString(
            StellarCallManager.EXTRA_CALL_KIND
        ) ?: "voice"
        val chatId = extras.getString(
            StellarCallManager.EXTRA_CHAT_ID
        )

        if (StellarCallManager.remaining(callId) <= 0L) return
        StellarCallManager.incomingFailed(callId)
        if (remote.isNotBlank() && (kind == "voice" || kind == "video")) {
            StellarCallManager.fallback(this, callId, remote, kind, chatId)
        }
    }

    override fun onCreateIncomingConnection(
        phoneAccount: PhoneAccountHandle,
        request: ConnectionRequest
    ): Connection {

        // Android Telecom can nest application extras under
        // EXTRA_INCOMING_CALL_EXTRAS instead of exposing them at top level.
        val requestExtras = request.extras ?: Bundle()
        val nestedExtras = requestExtras.getBundle(TelecomManager.EXTRA_INCOMING_CALL_EXTRAS)
        val extras = if (nestedExtras?.containsKey(StellarCallManager.EXTRA_CALL_ID) == true) {
            nestedExtras
        } else {
            requestExtras
        }

        val callId =
            extras.getString(StellarCallManager.EXTRA_CALL_ID).orEmpty()

        val remote =
            extras.getString(
                StellarCallManager.EXTRA_REMOTE_NICKNAME
            ).orEmpty()

        val kind =
            extras.getString(
                StellarCallManager.EXTRA_CALL_KIND
            ) ?: "voice"

        if (callId.isBlank()) {
            android.util.Log.e("StellarTelecom", "Incoming call missing callId; refusing invalid connection")
            return Connection.createFailedConnection(
                DisconnectCause(DisconnectCause.ERROR)
            )
        }

        if (StellarCallManager.remaining(callId) <= 0L) {
            return Connection.createFailedConnection(DisconnectCause(DisconnectCause.CANCELED))
        }
        val connection = StellarConnection(this)

        connection.callId = callId
        connection.remoteNickname = remote
        connection.kind = kind
        connection.chatId =
            extras.getString(StellarCallManager.EXTRA_CHAT_ID).orEmpty()

        connection.setConnectionProperties(
            Connection.PROPERTY_SELF_MANAGED
        )

        connection.setConnectionCapabilities(
            Connection.CAPABILITY_MUTE
        )

        connection.setAudioModeIsVoip(true)

        connection.setCallerDisplayName(
            if (remote.isBlank()) "Stellar ECC" else remote,
            TelecomManager.PRESENTATION_ALLOWED
        )

        connection.setAddress(
            Uri.parse("stellar:$callId"),
            TelecomManager.PRESENTATION_ALLOWED
        )

        connection.setVideoState(
            if (kind == "video") {
                VideoProfile.STATE_BIDIRECTIONAL
            } else {
                VideoProfile.STATE_AUDIO_ONLY
            }
        )

        StellarCallManager.registerConnection(callId, connection)
        connection.setRinging()
        StellarCallAudio.startIncomingRingtone(this, callId)

        StellarIncomingCallNotification.show(
            this,
            callId,
            remote,
            kind,
            connection.chatId.ifBlank { null }
        )

        return connection
    }

}

class StellarConnection(
    private val appContext: Context
) : Connection() {

    var callId = ""
    var remoteNickname = ""
    var kind = "voice"
    var chatId = ""

    private var terminalHandled = false

    override fun onAnswer() {
        if (terminalHandled || state == Connection.STATE_ACTIVE || StellarCallManager.remaining(callId) <= 0L) return
        StellarCallManager.silence(appContext, callId)
        // The user has accepted the call. Reflect that immediately in Android
        // Telecom while Flutter completes microphone and WebRTC negotiation.
        setActive()

        val foregroundIntent = Intent(
            appContext,
            StellarCallForegroundService::class.java,
        ).apply {
            action = StellarCallForegroundService.ACTION_START
            putExtra(
                StellarCallForegroundService.EXTRA_CALL_ID,
                callId,
            )
            putExtra(
                StellarCallForegroundService.EXTRA_REMOTE_NICKNAME,
                remoteNickname,
            )
            putExtra(
                StellarCallForegroundService.EXTRA_CALL_KIND,
                kind,
            )
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            appContext.startForegroundService(foregroundIntent)
        } else {
            appContext.startService(foregroundIntent)
        }

        StellarIncomingCallNotification.cancel(
            appContext,
            callId,
        )

        StellarIncomingCallActivity.launchAction(
            appContext,
            "answer",
            callId,
            remoteNickname,
            kind,
            chatId,
        )
    }

    override fun onReject() {
        if (terminalHandled) {
            return
        }
        terminalHandled = true
        StellarCallAudio.stop(callId)

        setDisconnected(
            android.telecom.DisconnectCause(android.telecom.DisconnectCause.REJECTED),
        )

        stopForegroundCallService()

        StellarIncomingCallNotification.cancel(
            appContext,
            callId,
        )

        StellarIncomingCallActivity.launchAction(
            appContext,
            "reject",
            callId,
            remoteNickname,
            kind,
            chatId,
        )

        StellarCallManager.removeConnection(callId)
        destroy()
    }

    override fun onDisconnect() {
        if (terminalHandled) {
            return
        }
        terminalHandled = true
        StellarCallAudio.stop(callId)

        setDisconnected(
            android.telecom.DisconnectCause(android.telecom.DisconnectCause.LOCAL),
        )

        stopForegroundCallService()

        StellarIncomingCallNotification.cancel(
            appContext,
            callId,
        )

        StellarIncomingCallActivity.launchAction(
            appContext,
            "end",
            callId,
            remoteNickname,
            kind,
            chatId,
        )

        StellarCallManager.removeConnection(callId)
        destroy()
    }

    internal fun finishFromFlutter() {
        if (terminalHandled) {
            return
        }

        // Prevent Telecom's onDisconnect callback from forwarding a
        // duplicate end action back to Flutter.
        terminalHandled = true
        StellarCallAudio.stop(callId)

        setDisconnected(
            DisconnectCause(DisconnectCause.REMOTE),
        )
        destroy()
    }

    private fun stopForegroundCallService() {
        if (callId.isBlank()) return
        StellarCallForegroundService.stopForCall(appContext, callId)
    }
}

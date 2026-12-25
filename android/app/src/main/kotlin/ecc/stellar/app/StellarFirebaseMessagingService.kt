package ecc.stellar.app

import android.util.Log
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import ecc.stellar.app.calls.StellarCallManager
import ecc.stellar.app.calls.StellarIncomingCallNotification

class StellarFirebaseMessagingService : FirebaseMessagingService() {
    override fun onCreate() {
        super.onCreate()
        try {
            // FCM displays a generic private Android alert in the background.
            // The app-owned channel is used to update/group it after decrypt.
            StellarMessageNotifications.ensureChannel(applicationContext)
        } catch (error: Throwable) {
            Log.e("StellarFCM", "Failed to prepare FCM message channel", error)
        }
    }

    override fun onMessageReceived(
        remoteMessage: RemoteMessage
    ) {
        super.onMessageReceived(remoteMessage)

        val data = remoteMessage.data

        if (WantedModeWipeState.hasPending(applicationContext)) return
        if (remoteMessage.notification != null && data["wake"] == "1" &&
            Regex("[0-9a-f]{64}").matches(data["wakeId"].orEmpty()) && data["type"] == null
        ) return // Native notification receiver owns combined message wakes.
        val sentAt = remoteMessage.sentTime
        if (data["type"] == "call" || data["type"] == "call-ended") {
            // Serialize with Telecom and Activity actions on the main looper.
            android.os.Handler(mainLooper).post {
                if (!WantedModeWipeState.hasPending(applicationContext)) {
                    routeCall(data, sentAt)
                    StellarNativePush.wakeForeground(applicationContext)
                }
            }
            return
        }

        if (data["type"] == "group-call" && StellarGroupCallWake.parse(data) == null) return
        // FCM owns the background alert for notification + data payloads.
        // Data-only wakes use WorkManager when no resumed engine is attached.
        if (!StellarNativePush.wakeForeground(applicationContext)) scheduleBackgroundMessageSync()
    }

    private fun routeCall(data: Map<String, String>, sentAt: Long) {
        if (data["type"] == "call-ended") {
            val callId = data["callId"].orEmpty()
            if (!Regex("[0-9a-fA-F]{32}").matches(callId)) {
                Log.w("StellarFCM", "Invalid call-ended wake ignored")
                return
            }
            // A call-ended wake is server-routed from an authenticated relay
            // peer. Cancel only this call ID so stale/out-of-order pushes
            // cannot dismiss a newer incoming call.
            StellarCallManager.setCallEnded(this, callId)
            Log.i("StellarFCM", "CALL_NOTIFICATION_CANCELLED: $callId")
            return
        }

        if (data["type"] == "call") {
            val budget = NativeCallWindow.budget(sentAt, System.currentTimeMillis())
            val id = data["callId"]?.trim() ?: return
            if (!Regex("[a-fA-F0-9]{32}").matches(id) || StellarCallWake.parse(data) == null) return
            if (StellarCallManager.beginRing(applicationContext, id, budget)) handleIncomingCall(data)
        }
    }

    override fun onDeletedMessages() {
        super.onDeletedMessages()
        // FCM may discard pending non-collapsible wakes after its per-device
        // queue limit. The durable relay remains authoritative; show one
        // recovery summary and drain it without reposting every message.
        Log.w("StellarFCM", "Pending FCM wakes were discarded; requesting full relay sync")
        if (WantedModeWipeState.hasPending(applicationContext)) return
        scheduleBackgroundMessageSync()
        runCatching { StellarMessageNotifications.showRecoverySummary(applicationContext) }
    }

    private fun scheduleBackgroundMessageSync() =
        StellarNativePush.schedule(applicationContext)

    private fun handleIncomingCall(
        data: Map<String, String>
    ) {
        val wake = StellarCallWake.parse(data)
        if (wake == null) {
            Log.w("StellarFCM", "P2-A invalid incoming call wake ignored")
            return
        }
        val callId = wake.callId
        val remote = wake.remote
        if (BlockedCallers.contains(applicationContext, remote)) {
            StellarCallManager.silence(applicationContext, callId)
            return
        }
        val kind = wake.kind
        val chatId = wake.chatId

        try {
            StellarCallManager.incoming(
                this,
                callId,
                remote,
                kind,
                chatId
            )
        } catch (error: Throwable) {
            // Telecom can reject an incoming call for platform/state reasons.
            // Keep the existing incoming-call notification as a fallback.
            try {
                ecc.stellar.app.calls.StellarCallAudio.startIncomingRingtone(this, callId)
                StellarIncomingCallNotification.show(
                    this,
                    callId,
                    remote,
                    kind,
                    chatId
                )
            } catch (_: Throwable) {
                // Do not crash the FCM service if notification setup also fails.
            }

            android.util.Log.e(
                "StellarFCM",
                "Telecom incoming call failed for $callId",
                error
            )
        }
    }

    override fun onNewToken(token: String) {
        super.onNewToken(token)

        if (token.isBlank()) {
            return
        }

        // FCM can rotate the registration token while Flutter is not
        // running. Wake the existing authenticated Flutter registration
        // path so Directory is updated with the new token.
        try {
            StellarNativePush.schedule(applicationContext, refresh = true)

            Log.d(
                "StellarFCM",
                "FIX4 FCM token refresh queued for authenticated registration"
            )
        } catch (error: Throwable) {
            Log.e(
                "StellarFCM",
                "FIX4 failed to schedule token refresh registration",
                error
            )
        }
    }
}

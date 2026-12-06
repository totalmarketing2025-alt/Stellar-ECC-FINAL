package ecc.stellar.app

import android.os.Build
import android.util.Log
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkManager

import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import ecc.stellar.app.calls.StellarCallManager
import ecc.stellar.app.calls.StellarIncomingCallNotification

class StellarFirebaseMessagingService : FirebaseMessagingService() {
    override fun onCreate() {
        super.onCreate()
        try {
            // FCM may auto-display notification payloads before invoking
            // onMessageReceived when the app is in the background.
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

        Log.i("StellarFCM", "Push received: type=" +
            (data["type"] ?: "message") +
            ", wake=" + (data["wake"] ?: "0") +
            ", wakeId=" + (data["wakeId"] ?: "none") +
            ", originalPriority=" + remoteMessage.originalPriority +
            ", deliveredPriority=" + remoteMessage.priority)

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

        if (data["type"] == "group-call") {
            val wake = StellarGroupCallWake.parse(data)
            if (wake == null) {
                Log.w("StellarFCM", "Invalid or expired group wake ignored")
                return
            }
            // Wake metadata is not an authenticated invitation. Never start
            // Telecom or capture media from this push. Reuse authenticated sync.
            scheduleBackgroundMessageSync()
            return
        }

        if (data["type"] == "call") {
            handleIncomingCall(data)
            return
        }

        if (data["wake"] == "1") {
            // The wake only starts authenticated sync. Foreground message
            // notifications are posted by RelayListener after decryption;
            // background FCM uses localized generic system text and never
            // exposes message content.
            scheduleBackgroundMessageSync()
            return
        }

        // Older data-only wake payloads also need authenticated sync. Avoid a
        // generic notification here because we cannot identify its message.
        scheduleBackgroundMessageSync()
    }

    override fun onDeletedMessages() {
        super.onDeletedMessages()
        // FCM may discard pending non-collapsible wakes after its per-device
        // queue limit. The relay is durable, so drain it and post one local
        // notification for every verified message in the queue.
        Log.w("StellarFCM", "Pending FCM wakes were discarded; requesting full relay sync")
        StellarMessageNotifications.showRecoverySummary(applicationContext)
        scheduleBackgroundMessageSync()
    }

    private fun scheduleBackgroundMessageSync() {
        try {
            // Persist a single pending bit before enqueueing. The relay queue
            // is authoritative, so several wake pings can be coalesced.
            StellarPushSyncSignal.markPending(applicationContext)
            val requestBuilder =
                OneTimeWorkRequestBuilder<StellarPushSyncWorker>()

            // High-priority FCM grants a brief expedited-work exemption on
            // Android 12+. Use it so the relay fetch finishes after the
            // messaging service callback has returned. Older Android versions
            // keep the regular WorkManager path to avoid an FGS notification.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                requestBuilder.setExpedited(
                    OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST
                )
            }

            val request = requestBuilder.build()

            WorkManager
                .getInstance(applicationContext)
                .enqueueUniqueWork(
                    "stellar-push-sync",
                    ExistingWorkPolicy.APPEND_OR_REPLACE,
                    request
                )

            Log.d(
                "StellarFCM",
                "Push sync scheduled; wake marked pending"
            )
        } catch (error: Throwable) {
            Log.e(
                "StellarFCM",
                "FIX1 failed to schedule push sync",
                error
            )
        }
    }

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
            scheduleBackgroundMessageSync()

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

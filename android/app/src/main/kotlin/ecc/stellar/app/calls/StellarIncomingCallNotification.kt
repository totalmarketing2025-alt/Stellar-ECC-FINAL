package ecc.stellar.app.calls

import ecc.stellar.app.R

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.os.Build
import android.content.Intent
import android.Manifest
import android.content.pm.PackageManager
import android.util.Log

object StellarIncomingCallNotification {

    const val CHANNEL_ID = "stellar_incoming_calls_v2"

    private fun id(callId: String): Int =
        200000 + kotlin.math.abs(callId.hashCode() % 100000)

    fun show(
        context: Context,
        callId: String,
        remoteNickname: String,
        kind: String,
        chatId: String?
    ) {
        val manager =
            context.getSystemService(Context.NOTIFICATION_SERVICE)
                as NotificationManager

        if (!manager.areNotificationsEnabled()) {
            Log.w("StellarFCM", "CALL_NOTIFICATION_BLOCKED: app notifications disabled")
            return
        }
        if (Build.VERSION.SDK_INT >= 33 &&
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                PackageManager.PERMISSION_GRANTED
        ) {
            Log.w("StellarFCM", "CALL_NOTIFICATION_BLOCKED: POST_NOTIFICATIONS denied")
            return
        }

        if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    context.getString(R.string.notification_channel_incoming_calls),
                    NotificationManager.IMPORTANCE_HIGH
                ).apply {
                    description = context.getString(R.string.notification_channel_incoming_calls_description)
                    setSound(null, null)
                }
            )
        }

        if (Build.VERSION.SDK_INT >= 26 &&
            manager.getNotificationChannel(CHANNEL_ID)?.importance ==
                NotificationManager.IMPORTANCE_NONE
        ) {
            Log.w("StellarFCM", "CALL_NOTIFICATION_BLOCKED: call channel disabled")
            return
        }

        val fullScreen = Intent(
            context,
            StellarIncomingCallActivity::class.java
        ).apply {
            action = StellarIncomingCallActivity.ACTION_INCOMING
            data = android.net.Uri.parse("stellar-call://incoming/$callId")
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
                putExtra(
                    StellarCallManager.EXTRA_CHAT_ID,
                    chatId
                )
            }
        }

        val answer = Intent(
            context,
            StellarIncomingCallActivity::class.java
        ).apply {
            // Notification action is a direct user gesture. Launching an Activity
            // here is allowed on modern Android, unlike starting one from a
            // background BroadcastReceiver or Telecom callback.
            action = StellarIncomingCallActivity.ACTION_ANSWER
            data = android.net.Uri.parse("stellar-call://incoming/$callId")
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
                putExtra(
                    StellarCallManager.EXTRA_CHAT_ID,
                    chatId
                )
            }
        }

        val reject = Intent(
            context,
            StellarIncomingCallActivity::class.java
        ).apply {
            action = StellarIncomingCallActivity.ACTION_REJECT
            data = android.net.Uri.parse("stellar-call://incoming/$callId")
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
                putExtra(
                    StellarCallManager.EXTRA_CHAT_ID,
                    chatId
                )
            }
        }

        val fullScreenPending = PendingIntent.getActivity(
            context,
            id(callId),
            fullScreen,
            PendingIntent.FLAG_UPDATE_CURRENT or
                PendingIntent.FLAG_IMMUTABLE
        )

        // Tapping the notification body should open the incoming-call screen
        // without answering. Keep this separate from the fullscreen intent and
        // action PendingIntents so Android resolves the correct behavior.
        val contentPending = PendingIntent.getActivity(
            context,
            id(callId) + 3,
            Intent(fullScreen),
            PendingIntent.FLAG_UPDATE_CURRENT or
                PendingIntent.FLAG_IMMUTABLE
        )

        val answerPending = PendingIntent.getActivity(
            context,
            id(callId) + 1,
            answer,
            PendingIntent.FLAG_UPDATE_CURRENT or
                PendingIntent.FLAG_IMMUTABLE
        )

        val rejectPending = PendingIntent.getActivity(
            context,
            id(callId) + 2,
            reject,
            PendingIntent.FLAG_UPDATE_CURRENT or
                PendingIntent.FLAG_IMMUTABLE
        )

        val builder =
            android.app.Notification.Builder(context, CHANNEL_ID)
                .setSmallIcon(ecc.stellar.app.R.drawable.ic_stat_stellar)
                .setContentTitle(
                    if (remoteNickname.isBlank()) {
                        context.getString(R.string.app_name)
                    } else {
                        remoteNickname
                    }
                )
                .setContentText(
                    if (kind == "video") {
                        context.getString(R.string.notification_incoming_video_call)
                    } else {
                        context.getString(R.string.notification_incoming_voice_call)
                    }
                )
                .setCategory(
                    android.app.Notification.CATEGORY_CALL
                )
                .setTimeoutAfter(StellarCallManager.remaining(callId).coerceAtLeast(1L))
                .setOnlyAlertOnce(true)
                .setOngoing(true)
                .setAutoCancel(false)
                .setContentIntent(contentPending)

        if (Build.VERSION.SDK_INT < 34 || manager.canUseFullScreenIntent()) {
            builder.setFullScreenIntent(fullScreenPending, true)
        }


        // CallStyle already provides Answer and Decline on Android 12+.
        // Add explicit actions only on older versions to avoid a third button.
        if (Build.VERSION.SDK_INT < 31) {
            builder.addAction(
                android.app.Notification.Action.Builder(null, context.getString(R.string.notification_answer), answerPending).build()
            ).addAction(
                android.app.Notification.Action.Builder(null, context.getString(R.string.notification_reject), rejectPending).build()
            )
        }

        if (Build.VERSION.SDK_INT >= 31) {
            builder.setStyle(
                android.app.Notification.CallStyle.forIncomingCall(
                    android.app.Person.Builder()
                        .setName(
                            if (remoteNickname.isBlank()) {
                                context.getString(R.string.app_name)
                            } else {
                                remoteNickname
                            }
                        )
                        .build(),
                    rejectPending,
                    answerPending
                )
            )
        }

        manager.notify("stellar.call.$callId", id(callId), builder.build())
        Log.i("StellarFCM", "CALL_NOTIFICATION_POSTED: $callId")
    }

    fun cancel(context: Context, callId: String) {
        val manager =
            context.getSystemService(Context.NOTIFICATION_SERVICE)
                as NotificationManager

        manager.cancel("stellar.call.$callId", id(callId))
    }
}

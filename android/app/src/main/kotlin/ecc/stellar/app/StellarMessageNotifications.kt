package ecc.stellar.app

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Color
import android.os.Build
import androidx.core.app.NotificationCompat

/** Posts one private message notification per verified envelope. */
object StellarMessageNotifications {

    private const val CHANNEL_ID = "stellar_messages"
    private const val LEGACY_SUMMARY_TAG = "stellar.messages.summary"
    private const val LEGACY_SUMMARY_ID = 42010

    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return

        val appContext = context.applicationContext
        val manager = appContext.getSystemService(Context.NOTIFICATION_SERVICE)
            as NotificationManager
        manager.createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID,
                appContext.getString(R.string.notification_channel_messages),
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                enableLights(true)
                lightColor = Color.rgb(139, 92, 246)
                description = appContext.getString(
                    R.string.notification_channel_messages_description,
                )
                lockscreenVisibility = android.app.Notification.VISIBILITY_PRIVATE
            },
        )
    }

    fun show(context: Context, messageKey: String): Boolean {
        return show(context, messageKey, recoverySummary = false)
    }

    fun showRecoverySummary(context: Context): Boolean {
        return show(context, "offline-sync-recovery", recoverySummary = true)
    }

    private fun show(
        context: Context,
        messageKey: String,
        recoverySummary: Boolean,
    ): Boolean {
        if (messageKey.isBlank()) return false
        if (Build.VERSION.SDK_INT >= 33 &&
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                PackageManager.PERMISSION_GRANTED
        ) return false

        val appContext = context.applicationContext
        val manager = appContext.getSystemService(Context.NOTIFICATION_SERVICE)
            as NotificationManager
        if (!manager.areNotificationsEnabled()) return false
        ensureChannel(appContext)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            manager.getNotificationChannel(CHANNEL_ID)?.importance ==
                NotificationManager.IMPORTANCE_NONE
        ) return false

        // Clear the old app-generated group summary when an upgraded install
        // receives its next message. Older versions could leave that second
        // card visible after the app update.
        manager.cancel(LEGACY_SUMMARY_TAG, LEGACY_SUMMARY_ID)

        val launchIntent = appContext.packageManager
            .getLaunchIntentForPackage(appContext.packageName)
            ?.apply {
                flags = android.content.Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    android.content.Intent.FLAG_ACTIVITY_SINGLE_TOP
            }
        val contentIntent = launchIntent?.let {
            PendingIntent.getActivity(
                appContext,
                stableId(messageKey),
                it,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
        }

        val tag = notificationTag(messageKey)
        val notification = NotificationCompat.Builder(appContext, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_stellar)
            .setContentTitle(
                if (recoverySummary) {
                    appContext.getString(R.string.notification_new_messages)
                } else {
                    appContext.getString(R.string.app_name)
                },
            )
            .setContentText(
                appContext.getString(
                    if (recoverySummary) {
                        R.string.notification_new_messages
                    } else {
                        R.string.notification_new_message
                    },
                ),
            )
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setAutoCancel(true)
            .setOnlyAlertOnce(true)
            .also { if (contentIntent != null) it.setContentIntent(contentIntent) }
            .build()

        // The FCM alert and the verified local alert share this exact key.
        // Posting only the message item avoids a second Android group-summary
        // card for the same message.
        manager.notify(tag, 0, notification)
        return true
    }

    private fun notificationTag(messageKey: String): String {
        val safeId = messageKey.filter {
            it.isLetterOrDigit() || it == '-' || it == '_'
        }.take(80).ifEmpty { "unknown" }
        return "stellar.message.$safeId"
    }

    private fun stableId(messageKey: String): Int = messageKey.hashCode()
}

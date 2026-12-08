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

/** Posts private, grouped message notifications keyed by envelope digest. */
object StellarMessageNotifications {

    private const val CHANNEL_ID = "stellar_messages"
    private const val GROUP_KEY = "ecc.stellar.app.MESSAGE_NOTIFICATIONS"
    private const val SUMMARY_TAG = "stellar.messages.summary"
    private const val SUMMARY_ID = 42010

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
            .setGroup(GROUP_KEY)
            .setGroupAlertBehavior(NotificationCompat.GROUP_ALERT_SUMMARY)
            .also { if (contentIntent != null) it.setContentIntent(contentIntent) }
            .build()

        // Stable envelope-digest keys update the FCM alert in place, while
        // separate messages remain separate notifications in the group.
        manager.notify(tag, 0, notification)
        updateSummary(appContext, manager)
        return true
    }

    private fun updateSummary(context: Context, manager: NotificationManager) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        val count = manager.activeNotifications.count {
            it.notification.group == GROUP_KEY && it.tag != SUMMARY_TAG
        }
        if (count == 0) {
            manager.cancel(SUMMARY_TAG, SUMMARY_ID)
            return
        }

        val launchIntent = context.packageManager
            .getLaunchIntentForPackage(context.packageName)
            ?.apply {
                flags = android.content.Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    android.content.Intent.FLAG_ACTIVITY_SINGLE_TOP
            }
        val contentIntent = launchIntent?.let {
            PendingIntent.getActivity(
                context,
                SUMMARY_ID,
                it,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
        }
        val summary = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_stellar)
            .setContentTitle(context.getString(R.string.notification_new_messages))
            .setContentText(context.getString(R.string.notification_new_messages))
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setGroup(GROUP_KEY)
            .setGroupSummary(true)
            .setNumber(count)
            .setOnlyAlertOnce(true)
            .also { if (contentIntent != null) it.setContentIntent(contentIntent) }
            .build()
        manager.notify(SUMMARY_TAG, SUMMARY_ID, summary)
    }

    private fun notificationTag(messageKey: String): String {
        val safeId = messageKey.filter {
            it.isLetterOrDigit() || it == '-' || it == '_'
        }.take(80).ifEmpty { "unknown" }
        return "stellar.message.$safeId"
    }

    private fun stableId(messageKey: String): Int = messageKey.hashCode()
}

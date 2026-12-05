package ecc.stellar.app

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Color
import android.os.Build
import android.util.Log

/** Posts one private notification for a newly received message. */
object StellarMessageNotifications {

    private const val CHANNEL_ID = "stellar_messages"

    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < 26) return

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
            },
        )
    }

    @Suppress("UNUSED_PARAMETER")
    fun show(context: Context, messageKey: String): Boolean {
        // FCM owns Android message notifications. Do not create a second
        // local system notification from foreground/background message paths.
        Log.d(
            "StellarFCM",
            "Local message notification suppressed; using FCM notification path"
        )
        return false
    }

    private fun baseBuilder(
        context: Context,
        pending: PendingIntent?,
    ): Notification.Builder {
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            Notification.Builder(context, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }

        builder
            .setSmallIcon(R.drawable.ic_stat_stellar)
            .setContentTitle(context.getString(R.string.app_name))
            .setContentText(context.getString(R.string.notification_new_message))
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setAutoCancel(true)

        if (pending != null) builder.setContentIntent(pending)
        return builder
    }

    private fun notificationTag(messageKey: String): String {
        val safeId = messageKey.filter { it.isLetterOrDigit() || it == '-' || it == '_' }
            .take(80)
            .ifEmpty { "unknown" }
        return "stellar.message.$safeId"
    }
}

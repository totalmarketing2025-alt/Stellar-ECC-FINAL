package ecc.stellar.app

import android.os.Build
import android.util.Log
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkManager

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import io.flutter.plugin.common.MethodChannel

internal object StellarNativePush {
    private val policy = NativeNotificationPolicy()
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var foreground: MethodChannel? = null

    fun resume(channel: MethodChannel) { foreground = channel }
    fun pause(channel: MethodChannel) {
        if (foreground === channel) foreground = null
    }

    fun opened(key: String?) = policy.remember(key, SystemClock.elapsedRealtime())

    fun post(context: Context, channel: MethodChannel, key: String): Boolean {
        if (WantedModeWipeState.hasPending(context) ||
            !policy.shouldPost(key, foreground === channel, SystemClock.elapsedRealtime())) return false
        val shown = StellarMessageNotifications.show(context, key)
        if (shown) opened(key)
        return shown
    }

    fun wakeForeground(context: Context): Boolean {
        val channel = foreground ?: return false
        return main.post {
            var finished = false
            fun finish(ok: Boolean) {
                if (finished) return
                finished = true
                if (!ok) java.util.concurrent.ForkJoinPool.commonPool().execute { schedule(context) }
            }
            if (foreground !== channel) {
                finish(false)
                return@post
            }
            main.postDelayed({ finish(false) }, 5000L)
            channel.invokeMethod("wakeRelay", null, object : MethodChannel.Result {
                override fun success(result: Any?) = finish(result == true)
                override fun error(code: String, message: String?, details: Any?) = finish(false)
                override fun notImplemented() = finish(false)
            })
        }
    }

    fun schedule(applicationContext: android.content.Context, refresh: Boolean = false) {
        try {
            // Persist a wake generation before enqueueing. The relay queue
            // is authoritative, so several wake pings can be coalesced.
            StellarPushSyncSignal.markPending(applicationContext, refresh)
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

}

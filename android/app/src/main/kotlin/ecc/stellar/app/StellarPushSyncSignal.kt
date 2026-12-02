package ecc.stellar.app

import android.content.Context

/** Coalesces multiple FCM wake pings into a single authenticated queue sync. */
object StellarPushSyncSignal {
    private const val PREFS = "stellar_push_sync"
    private const val KEY_PENDING = "pending_wake"

    @Synchronized
    fun markPending(context: Context) {
        context.applicationContext
            .getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_PENDING, true)
            .commit()
    }

    @Synchronized
    fun consumePending(context: Context): Boolean {
        val prefs = context.applicationContext
            .getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val pending = prefs.getBoolean(KEY_PENDING, false)
        if (pending) {
            prefs.edit().remove(KEY_PENDING).commit()
        }
        return pending
    }
}

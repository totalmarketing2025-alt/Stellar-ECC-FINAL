package ecc.stellar.app

import android.content.Context
import android.content.SharedPreferences

/** A ticket stays pending across worker cancellation and process death. */
internal object StellarPushSyncSignal {
    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences("stellar_push_sync", Context.MODE_PRIVATE)

    private fun current(p: SharedPreferences) = SyncTicket(
        p.getLong("wake", if (p.getBoolean("pending_wake", false)) 1L else 0L),
        p.getLong("token", if (p.getBoolean("pending_wake", false)) 1L else 0L)
    )

    private fun done(p: SharedPreferences) =
        SyncTicket(p.getLong("done", 0L), p.getLong("registered", 0L))

    @Synchronized fun markPending(context: Context, refresh: Boolean = false) {
        val p = prefs(context)
        val ticket = current(p).next(refresh)
        check(p.edit().putLong("wake", ticket.wake).putLong("token", ticket.token)
            .remove("pending_wake").commit())
    }

    @Synchronized fun pending(context: Context): SyncTicket? {
        val p = prefs(context)
        return current(p).takeIf { it.pendingAfter(done(p)) }
    }

    @Synchronized fun needsToken(context: Context, ticket: SyncTicket) =
        ticket.token > done(prefs(context)).token

    @Synchronized fun finish(context: Context, ticket: SyncTicket) {
        val p = prefs(context)
        val previous = done(p)
        check(p.edit().putLong("done", maxOf(previous.wake, ticket.wake))
            .putLong("registered", maxOf(previous.token, ticket.token)).commit())
    }
}

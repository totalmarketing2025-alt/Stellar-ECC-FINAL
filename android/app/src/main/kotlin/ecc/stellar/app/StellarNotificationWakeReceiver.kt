package ecc.stellar.app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import java.util.concurrent.Executors

/**
 * Android's Firebase SDK handles notification + data in the system tray when
 * backgrounded and skips onMessageReceived. Only request authenticated sync.
 * Never display or interpret any message content from this broadcast.
 */
class StellarNotificationWakeReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != "com.google.android.c2dm.intent.RECEIVE" ||
            intent.getStringExtra("wake") != "1" ||
            intent.getStringExtra("gcm.n.e") != "1" ||
            !Regex("[0-9a-f]{64}").matches(intent.getStringExtra("wakeId").orEmpty())
        ) return
        val app = context.applicationContext
        val pending = goAsync()
        executor.execute {
            try {
                if (!WantedModeWipeState.hasPending(app) && !StellarNativePush.wakeForeground(app)) {
                    StellarNativePush.schedule(app)
                }
            } finally {
                pending.finish()
            }
        }
    }

    companion object {
        private val executor = Executors.newSingleThreadExecutor()
    }
}

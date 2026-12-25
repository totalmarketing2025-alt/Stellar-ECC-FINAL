package ecc.stellar.app

import android.content.Context
import android.util.Log
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runInterruptible

class StellarPushSyncWorker(
    appContext: Context,
    workerParams: WorkerParameters
) : CoroutineWorker(appContext, workerParams) {
    override suspend fun doWork(): Result = try {
        runInterruptible(Dispatchers.IO) {
            // Bound a burst. Each new ticket also has a successor in the unique chain.
            repeat(3) {
                val ticket = StellarPushSyncSignal.pending(applicationContext)
                    ?: return@runInterruptible Result.success()
                val register = StellarPushSyncSignal.needsToken(applicationContext, ticket)
                if (!StellarPushBackgroundRunner.run(applicationContext, register)) {
                    return@runInterruptible Result.retry()
                }
                StellarPushSyncSignal.finish(applicationContext, ticket)
            }
            if (StellarPushSyncSignal.pending(applicationContext) == null) Result.success()
            else Result.retry()
        }
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: Exception) {
        Log.e("StellarFCM", "Push sync failed", error)
        Result.retry()
    }
}

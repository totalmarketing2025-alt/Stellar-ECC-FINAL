package ecc.stellar.app

import android.content.Context
import android.util.Log
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters

class StellarPushSyncWorker(
    appContext: Context,
    workerParams: WorkerParameters
) : CoroutineWorker(appContext, workerParams) {

    override suspend fun doWork(): Result {
        return try {
            var shouldSync = StellarPushSyncSignal.consumePending(applicationContext)
            if (!shouldSync) {
                Log.d(
                    "StellarFCM",
                    "Skipping redundant queued push sync"
                )
                return Result.success()
            }

            // A wake received during a sync sets the pending bit. Drain again
            // in the same worker instead of starting another Flutter engine.
            while (shouldSync) {
                Log.d("StellarFCM", "Push sync started")
                val success = StellarPushBackgroundRunner.run(applicationContext)
                if (!success) {
                    StellarPushSyncSignal.markPending(applicationContext)
                    Log.w("StellarFCM", "Push sync incomplete; retrying")
                    return Result.retry()
                }
                shouldSync = StellarPushSyncSignal.consumePending(applicationContext)
            }

            Log.d("StellarFCM", "Push sync completed")
            Result.success()
        } catch (error: Throwable) {
            StellarPushSyncSignal.markPending(applicationContext)
            Log.e(
                "StellarFCM",
                "Push sync worker failed",
                error
            )

            Result.retry()
        }
    }
}

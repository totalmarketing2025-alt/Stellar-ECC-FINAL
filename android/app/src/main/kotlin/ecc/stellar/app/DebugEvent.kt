package ecc.stellar.app

import android.util.Log

/** Keep identifiers and exception payloads out of Logcat, even during development. */
internal fun debugEvent(code: String) {
    if (BuildConfig.DEBUG) Log.d("Stellar", code)
}

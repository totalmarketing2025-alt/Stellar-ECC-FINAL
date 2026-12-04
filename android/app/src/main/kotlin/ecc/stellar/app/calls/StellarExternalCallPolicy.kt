package ecc.stellar.app.calls

import android.content.Context
import android.media.AudioManager

/**
 * Detects a call owned by another Android app from the system-wide audio mode.
 * This is best-effort: some VoIP apps do not publish a call audio mode.
 */
internal object StellarExternalCallPolicy {
    fun isCallAudioMode(mode: Int): Boolean =
        mode == AudioManager.MODE_IN_CALL ||
            mode == AudioManager.MODE_IN_COMMUNICATION

    fun isExternalCallActive(context: Context): Boolean {
        val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            ?: return false
        return isCallAudioMode(audioManager.mode)
    }
}

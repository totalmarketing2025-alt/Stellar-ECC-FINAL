package ecc.stellar.app.calls

import android.media.AudioManager
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class StellarExternalCallPolicyTest {
    @Test
    fun recognizesTelephonyCallAudioMode() {
        assertTrue(StellarExternalCallPolicy.isCallAudioMode(AudioManager.MODE_IN_CALL))
    }

    @Test
    fun recognizesCommunicationAppAudioMode() {
        assertTrue(StellarExternalCallPolicy.isCallAudioMode(AudioManager.MODE_IN_COMMUNICATION))
    }

    @Test
    fun ignoresNormalAndRingtoneModes() {
        assertFalse(StellarExternalCallPolicy.isCallAudioMode(AudioManager.MODE_NORMAL))
        assertFalse(StellarExternalCallPolicy.isCallAudioMode(AudioManager.MODE_RINGTONE))
    }
}

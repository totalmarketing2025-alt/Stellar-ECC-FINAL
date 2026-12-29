package ecc.stellar.app

import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class StellarDirectCallWakePolicyTest {
    private val invitation = mapOf(
        "type" to "call",
        "callId" to "0123456789abcdef0123456789abcdef",
        "remoteNickname" to "alice",
        "kind" to "video"
    )

    @Test fun onlyExplicitV2CanRingOrDismissFromFcm() {
        for (type in listOf("call", "call-ended")) {
            val wake = invitation + ("type" to type)
            assertTrue(StellarDirectCallWakePolicy.supports(wake + ("signalingVersion" to "2")))
            assertFalse(StellarDirectCallWakePolicy.supports(wake))
            for (value in listOf("1", "", "3", "02", "2.0", "2 ", "2\n")) {
                assertFalse(StellarDirectCallWakePolicy.supports(wake + ("signalingVersion" to value)))
            }
        }
    }

    @Test fun groupsAndMessagesNeverEnterDirectCallUi() {
        for (type in listOf("group-call", "message", "")) {
            assertFalse(StellarDirectCallWakePolicy.supports(
                mapOf("type" to type, "signalingVersion" to "2")
            ))
        }
    }

    @Test fun localFlutterPresentationDoesNotDependOnFcmVersion() {
        assertNotNull(StellarCallWake.parse(invitation))
        assertFalse(StellarDirectCallWakePolicy.supports(invitation))
    }
}

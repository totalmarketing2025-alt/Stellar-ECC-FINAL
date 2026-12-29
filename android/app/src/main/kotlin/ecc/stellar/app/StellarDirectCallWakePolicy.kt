package ecc.stellar.app

/**
 * Compatibility check for FCM hints only. This does not authenticate calls.
 * The Flutter path validates the encrypted, signed invitation independently.
 */
internal object StellarDirectCallWakePolicy {
    fun supports(data: Map<String, String>): Boolean =
        data["signalingVersion"] == "2" &&
            (data["type"] == "call" || data["type"] == "call-ended")
}

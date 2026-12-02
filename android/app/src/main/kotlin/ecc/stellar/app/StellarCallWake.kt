package ecc.stellar.app

/**
 * Strictly validates the metadata used to wake the native incoming-call path.
 * This is not call authentication: the actual offer is authenticated in Flutter.
 */
internal data class StellarCallWake(
    val callId: String,
    val remote: String,
    val kind: String,
    val chatId: String?
) {
    companion object {
        fun parse(data: Map<String, String>): StellarCallWake? {
            if (data["type"] != "call") return null
            val rawCallId = data["callId"].orEmpty()
            val rawRemote = (data["from"]?.takeIf { it.isNotBlank() }
                ?: data["remoteNickname"]).orEmpty()
            // Reject control characters before trimming so newline/tab suffixes
            // cannot be normalized into otherwise valid identifiers.
            if (rawCallId.any { Character.isISOControl(it) } ||
                rawRemote.any { Character.isISOControl(it) }) return null
            val callId = rawCallId.trim()
            val remote = rawRemote.trim()
            val kind = data["kind"]?.lowercase()?.trim() ?: "voice"
            if (callId.isEmpty() || callId.length > 128 ||
                remote.isEmpty() || remote.length > 128 ||
                kind !in setOf("voice", "video")) return null
            return StellarCallWake(callId, remote, kind,
                data["chatId"]?.takeIf { it.isNotBlank() && it.length <= 128 })
        }
    }
}

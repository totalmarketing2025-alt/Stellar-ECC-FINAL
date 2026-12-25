package ecc.stellar.app

/** Called on the main looper, including Telecom callbacks. */
internal class NativeCallWindow {
    private val deadlines = mutableMapOf<String, Long>()
    private val closed = LinkedHashMap<String, Long>()

    fun begin(id: String, now: Long, remaining: Long): Boolean {
        if (remaining <= 0 || id in deadlines || suppressed(id, now)) return false
        deadlines[id] = now + remaining.coerceAtMost(RING_MS)
        return true
    }

    fun suppressed(id: String, now: Long): Boolean {
        closed.entries.removeAll { it.value <= now }
        return id in closed
    }

    fun remaining(id: String, now: Long): Long =
        deadlines[id]?.let { (it - now).coerceAtLeast(0L) } ?: 0L

    fun close(id: String, now: Long) {
        deadlines.remove(id)
        closed[id] = now + 120_000L
        while (closed.size > 256) closed.remove(closed.keys.first())
    }

    companion object {
        const val RING_MS = 45_000L
        fun budget(sentAt: Long, now: Long): Long =
            if (sentAt <= 0L) RING_MS
            else (RING_MS - (now - sentAt).coerceAtLeast(0L)).coerceAtLeast(0L)
    }
}

internal class NativeNotificationPolicy {
    private val seen = LinkedHashMap<String, Long>()
    private val digest = Regex("[a-f0-9]{64}")

    fun remember(key: String?, now: Long) {
        if (key == null || !digest.matches(key)) return
        seen.remove(key)
        seen[key] = now + 120_000L
        while (seen.size > 128) seen.remove(seen.keys.first())
    }

    fun shouldPost(key: String, resumed: Boolean, now: Long): Boolean {
        seen.entries.removeAll { it.value <= now }
        return resumed && digest.matches(key) && key !in seen
    }
}

internal data class SyncTicket(val wake: Long, val token: Long) {
    fun pendingAfter(done: SyncTicket) = wake > done.wake || token > done.token
    fun next(refresh: Boolean) = SyncTicket(wake + 1, if (refresh) token + 1 else token)
}

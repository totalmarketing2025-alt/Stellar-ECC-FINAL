package ecc.stellar.app.calls

import android.content.Context

/**
 * Native state for invitations verified by Flutter, never raw FCM metadata.
 * No media or Telecom connection is started by this registry.
 *
 * Pending invitation/action tokens are persisted briefly so a verified
 * background notification remains actionable if Android recreates the app
 * process before the user taps it.
 */
internal object StellarGroupCallManager {
    private const val MAX_PENDING = 4
    private const val TTL_MS = 45_000L
    private const val PREFS = "stellar_group_call_invitations_v1"
    private const val PENDING_PREFIX = "pending:"
    private const val TOKEN_PREFIX = "token:"
    private val roomPattern = Regex("[0-9a-f]{32}")

    private fun preferences(context: Context) =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun removeExpired(context: Context, now: Long): Set<String> {
        val prefs = preferences(context)
        val expired = prefs.all
            .filter { (key, value) ->
                key.startsWith(PENDING_PREFIX) &&
                    (value as? Long ?: 0L) <= now
            }
            .keys
            .map { it.removePrefix(PENDING_PREFIX) }
            .toSet()
        if (expired.isNotEmpty()) {
            val editor = prefs.edit()
            expired.forEach { roomId ->
                editor.remove(PENDING_PREFIX + roomId)
                editor.remove(TOKEN_PREFIX + roomId)
            }
            editor.apply()
        }
        return expired
    }

    @Synchronized
    fun actionToken(context: Context, roomId: String): String? {
        if (!roomPattern.matches(roomId)) return null
        val now = System.currentTimeMillis()
        val prefs = preferences(context)
        removeExpired(context, now)
        val expires = prefs.getLong(PENDING_PREFIX + roomId, 0L)
        if (expires <= now) return null
        val existing = prefs.getString(TOKEN_PREFIX + roomId, null)
        if (!existing.isNullOrBlank()) return existing
        val token = java.util.UUID.randomUUID().toString()
        prefs.edit().putString(TOKEN_PREFIX + roomId, token).commit()
        return token
    }

    @Synchronized
    fun consumeActionToken(context: Context, roomId: String, token: String?): Boolean {
        if (!roomPattern.matches(roomId) || token == null) return false
        val now = System.currentTimeMillis()
        val prefs = preferences(context)
        removeExpired(context, now)
        val expires = prefs.getLong(PENDING_PREFIX + roomId, 0L)
        if (expires <= now || prefs.getString(TOKEN_PREFIX + roomId, null) != token) {
            return false
        }
        prefs.edit().remove(TOKEN_PREFIX + roomId).commit()
        return true
    }

    @Synchronized
    fun registerVerifiedInvitation(context: Context, roomId: String): Boolean {
        if (!roomPattern.matches(roomId)) return false
        val now = System.currentTimeMillis()
        val prefs = preferences(context)
        removeExpired(context, now)
        val pending = prefs.all.keys
            .filter { it.startsWith(PENDING_PREFIX) }
        if (PENDING_PREFIX + roomId in pending || pending.size >= MAX_PENDING) {
            return false
        }
        return prefs.edit()
            .putLong(PENDING_PREFIX + roomId, now + TTL_MS)
            .commit()
    }

    @Synchronized
    fun consumeInvitation(context: Context, roomId: String): Boolean {
        if (!roomPattern.matches(roomId)) return false
        val now = System.currentTimeMillis()
        val prefs = preferences(context)
        removeExpired(context, now)
        val expires = prefs.getLong(PENDING_PREFIX + roomId, 0L)
        prefs.edit()
            .remove(PENDING_PREFIX + roomId)
            .remove(TOKEN_PREFIX + roomId)
            .commit()
        return expires > now
    }

    @Synchronized
    fun dismiss(context: Context, roomId: String) {
        if (!roomPattern.matches(roomId)) return
        preferences(context).edit()
            .remove(PENDING_PREFIX + roomId)
            .remove(TOKEN_PREFIX + roomId)
            .apply()
    }

    @Synchronized
    fun clear(context: Context) {
        preferences(context).edit().clear().apply()
    }
}

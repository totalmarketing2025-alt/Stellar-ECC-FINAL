package ecc.stellar.app

import android.content.Context
import java.security.MessageDigest
import java.util.Locale

internal object BlockedCallers {
    const val PREFS = "stellar_blocked_callers_v1"

    private fun digest(peer: String): String = android.util.Base64.encodeToString(
        MessageDigest.getInstance("SHA-256")
            .digest(peer.trim().lowercase(Locale.ROOT).toByteArray(Charsets.UTF_8)),
        android.util.Base64.NO_WRAP
    )

    fun replace(context: Context, peers: List<String>): Boolean =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putStringSet("peers", peers.map(::digest).toSet()).commit()

    fun contains(context: Context, peer: String): Boolean =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getStringSet("peers", emptySet())?.contains(digest(peer)) == true
}

package ecc.stellar.app.calls

import ecc.stellar.app.debugEvent
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.media.ToneGenerator

object StellarCallAudio {
    private data class FocusEntry(
        val manager: AudioManager,
        val request: AudioFocusRequest
    )

    private val incomingPlayers = mutableMapOf<String, MediaPlayer>()
    private val outgoingTones = mutableMapOf<String, ToneGenerator>()
    private val audioFocus = mutableMapOf<String, FocusEntry>()

    private fun ringtoneAttributes(): AudioAttributes =
        AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()

    private fun requestAudioFocus(context: Context, callId: String) {
        try {
            val manager = context.applicationContext
                .getSystemService(Context.AUDIO_SERVICE) as AudioManager

            val request = AudioFocusRequest.Builder(
                AudioManager.AUDIOFOCUS_GAIN_TRANSIENT
            )
                .setAudioAttributes(ringtoneAttributes())
                .setOnAudioFocusChangeListener { _ ->
                    debugEvent("AUDIO_FOCUS_CHANGED")
                }
                .setAcceptsDelayedFocusGain(false)
                .setWillPauseWhenDucked(false)
                .build()

            val result = manager.requestAudioFocus(request)
            audioFocus[callId] = FocusEntry(manager, request)
            debugEvent("AUDIO_FOCUS_REQUESTED")

            if (result != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                debugEvent("AUDIO_FOCUS_NOT_GRANTED")
            }
        } catch (_: Exception) {
            debugEvent("AUDIO_FOCUS_REQUEST_FAILED")
        }
    }

    private fun abandonAudioFocus(callId: String) {
        audioFocus.remove(callId)?.let { entry ->
            runCatching {
                entry.manager.abandonAudioFocusRequest(entry.request)
            }.onFailure {
                debugEvent("AUDIO_FOCUS_ABANDON_FAILED")
            }
        }
    }

    @Synchronized
    fun startIncomingRingtone(context: Context, callId: String) {
        if (callId.isBlank()) return
        stop(callId)

        val uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
            ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)

        if (uri == null) {
            debugEvent("RINGTONE_UNAVAILABLE")
            return
        }

        requestAudioFocus(context, callId)
        val player = MediaPlayer()

        try {
            player.setAudioAttributes(ringtoneAttributes())
            player.isLooping = true
            player.setDataSource(context.applicationContext, uri)
            incomingPlayers[callId] = player

            player.setOnPreparedListener { prepared ->
                synchronized(this) {
                    if (incomingPlayers[callId] === prepared) {
                        runCatching {
                            prepared.start()
                            debugEvent("RINGTONE_STARTED")
                        }.onFailure {
                            debugEvent("RINGTONE_START_FAILED")
                            incomingPlayers.remove(callId)
                            runCatching { prepared.release() }
                            abandonAudioFocus(callId)
                        }
                    } else {
                        runCatching { prepared.release() }
                    }
                }
            }

            player.setOnErrorListener { failed, _, _ ->
                synchronized(this) {
                    if (incomingPlayers[callId] === failed) {
                        incomingPlayers.remove(callId)
                    }
                    runCatching { failed.release() }
                    abandonAudioFocus(callId)
                }
                debugEvent("RINGTONE_PLAYBACK_FAILED")
                true
            }

            player.prepareAsync()
            debugEvent("RINGTONE_PREPARING")
        } catch (error: Exception) {
            incomingPlayers.remove(callId)
            runCatching { player.release() }
            abandonAudioFocus(callId)
            debugEvent("RINGTONE_SETUP_FAILED")
        }
    }

    @Synchronized
    fun startOutgoingRingback(context: Context, callId: String) {
        if (callId.isBlank()) return
        stop(callId)
        requestAudioFocus(context, callId)

        try {
            val tone = ToneGenerator(AudioManager.STREAM_RING, 80)
            outgoingTones[callId] = tone

            if (tone.startTone(ToneGenerator.TONE_SUP_RINGTONE, 60_000)) {
                debugEvent("RINGBACK_STARTED")
            } else {
                outgoingTones.remove(callId)
                runCatching { tone.release() }
                abandonAudioFocus(callId)
                debugEvent("RINGBACK_REJECTED")
            }
        } catch (error: Exception) {
            outgoingTones.remove(callId)?.let {
                runCatching { it.release() }
            }
            abandonAudioFocus(callId)
            debugEvent("RINGBACK_FAILED")
        }
    }

    @Synchronized
    fun stop(callId: String) {
        if (callId.isBlank()) return

        incomingPlayers.remove(callId)?.let { player ->
            runCatching { if (player.isPlaying) player.stop() }
            runCatching { player.reset() }
            runCatching { player.release() }
        }

        outgoingTones.remove(callId)?.let { tone ->
            runCatching { tone.stopTone() }
            runCatching { tone.release() }
        }

        abandonAudioFocus(callId)
        debugEvent("CALL_AUDIO_STOPPED")
    }
}

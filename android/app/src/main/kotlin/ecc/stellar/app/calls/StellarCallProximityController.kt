package ecc.stellar.app.calls

import android.content.Context
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager

/** Owns the proximity screen-off lock only while the call UI is foregrounded. */
class StellarCallProximityController(context: Context) {
    private val powerManager =
        context.applicationContext.getSystemService(Context.POWER_SERVICE) as PowerManager
    private val audioManager =
        context.applicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val wakeLock = if (
        powerManager.isWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK)
    ) {
        powerManager.newWakeLock(
            PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK,
            "ecc.stellar.app:CallProximity",
        ).apply { setReferenceCounted(false) }
    } else {
        null
    }

    private var requested = false
    private var resumed = false
    private var audioCallbackRegistered = false
    private val audioDeviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) {
            synchronized(this@StellarCallProximityController) { updateLock() }
        }

        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
            synchronized(this@StellarCallProximityController) { updateLock() }
        }
    }

    @Synchronized
    fun setEnabled(enabled: Boolean): Boolean {
        requested = enabled
        if (enabled && resumed) registerAudioCallback() else unregisterAudioCallback()
        updateLock()
        return wakeLock != null
    }

    @Synchronized
    fun onActivityResumed() {
        resumed = true
        if (requested) registerAudioCallback()
        updateLock()
    }

    @Synchronized
    fun onActivityPaused() {
        resumed = false
        unregisterAudioCallback()
        updateLock()
    }

    @Synchronized
    fun release() {
        requested = false
        resumed = false
        unregisterAudioCallback()
        updateLock()
    }

    private fun updateLock() {
        val shouldHold = requested && resumed && wakeLock != null &&
            isEarpieceRoute()
        try {
            if (shouldHold && wakeLock?.isHeld != true) {
                // A bounded lock is a final guard against leaks after process/UI failures.
                wakeLock?.acquire(12 * 60 * 60 * 1000L)
            } else if (!shouldHold && wakeLock?.isHeld == true) {
                wakeLock?.release()
            }
        } catch (_: RuntimeException) {
            // Sensor/PowerManager failures must never interrupt the call UI.
        }
    }

    @Suppress("DEPRECATION")
    private fun isEarpieceRoute(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            return when (audioManager.communicationDevice?.type) {
                AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> true
                null -> !audioManager.isSpeakerphoneOn && !hasExternalOutput()
                else -> false
            }
        }
        return !audioManager.isSpeakerphoneOn &&
            !audioManager.isBluetoothScoOn &&
            !audioManager.isBluetoothA2dpOn &&
            !audioManager.isWiredHeadsetOn
    }

    private fun hasExternalOutput(): Boolean =
        audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any { device ->
            device.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                device.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                device.type == AudioDeviceInfo.TYPE_USB_HEADSET ||
                device.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                device.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP ||
                (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                    device.type == AudioDeviceInfo.TYPE_BLE_HEADSET)
        }

    private fun registerAudioCallback() {
        if (audioCallbackRegistered) return
        try {
            audioManager.registerAudioDeviceCallback(
                audioDeviceCallback,
                Handler(Looper.getMainLooper()),
            )
            audioCallbackRegistered = true
        } catch (_: RuntimeException) {
            // Lack of audio-route monitoring must not affect call setup.
        }
    }

    private fun unregisterAudioCallback() {
        if (!audioCallbackRegistered) return
        try {
            audioManager.unregisterAudioDeviceCallback(audioDeviceCallback)
        } catch (_: RuntimeException) {
            // The activity can safely continue after callback cleanup errors.
        } finally {
            audioCallbackRegistered = false
        }
    }
}

package ecc.stellar.app

import android.content.Intent
import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ResultReceiver
import android.os.Bundle
import android.app.NotificationManager
import android.net.Uri
import android.provider.Settings
import android.content.Context
import android.media.AudioManager
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {

    companion object {
        private const val CHANNEL = "ecc.stellar.app/calls"
        private const val WANTED_MODE_CHANNEL = "ecc.stellar.app/wanted_mode_monitor"
        private const val WANTED_NAVIGATION_CHANNEL = "ecc.stellar.app/wanted_mode_navigation"
        private const val EDGE_CHANNEL = "ecc.stellar.app/edge_lighting"
        private const val FOREGROUND_PUSH_CHANNEL = "ecc.stellar.app/push_foreground"
        private const val OPEN_WANTED_SECURITY_ACTION = "ecc.stellar.app.OPEN_WANTED_SECURITY"
        private const val WANTED_NAV_PREFS = "stellar_wanted_navigation"
        private const val PREF_PENDING_SECURITY_NAVIGATION = "pending_security_navigation"
        private const val PREF_PENDING_SECURITY_CHALLENGE_ID = "pending_security_challenge_id"
        private const val CALL_ACTION = "ecc.stellar.app.CALL_ACTION"
        private const val SHARE_CHANNEL = "ecc.stellar.app/share"
        private const val SHARE_PREFS = "stellar_shared_content"
        private const val PREF_PENDING_SHARED_CONTENT = "pending_shared_content"
        private const val MAX_SHARED_FILE_BYTES = 8L * 1024L * 1024L
        private const val MAX_SHARED_ITEMS = 10
        private const val METHOD_INCOMING_ACTION = "incomingCallAction"
        private const val METHOD_SET_CALL_ACTION_HANDLER_READY = "setCallActionHandlerReady"
        private const val METHOD_SET_CALL_ACTIVE = "setCallActive"
        private const val METHOD_SET_CALL_ENDED = "setCallEnded"
        private const val METHOD_START_OUTGOING_RINGBACK = "startOutgoingRingback"
        private const val METHOD_STOP_CALL_RINGTONE = "stopCallRingtone"
        private const val METHOD_START_OUTGOING_CALL_FOREGROUND = "startOutgoingCallForeground"
        private const val METHOD_STOP_OUTGOING_CALL_FOREGROUND = "stopOutgoingCallForeground"

        private const val PREFS_NAME = "stellar_call_state"
        private const val PREF_PENDING_ACTION = "pending_call_action"
        private const val SYSTEM_PERMISSION_REQUEST_CODE = 7304
        private const val PERMISSION_PREFS = "stellar_permissions"
        private const val PREF_NOTIFICATION_PERMISSION_REQUESTED = "notifications_requested_v1"
        private const val PREF_FULL_SCREEN_SETTINGS_OPENED = "full_screen_settings_opened_v1"
    }

    private var groupChannel: MethodChannel? = null
    private val pendingGroupActions = linkedMapOf<String, Map<String, String>>()

    private var callChannel: MethodChannel? = null
    private var shareChannel: MethodChannel? = null
    private lateinit var wantedModeEventMonitor: WantedModeEventMonitor
    private lateinit var wantedModeChallengeStore: WantedModeChallengeStore
    private lateinit var callProximityController: ecc.stellar.app.calls.StellarCallProximityController
    private var callActionHandlerReady = false
    private var pendingSystemPermissionResult: MethodChannel.Result? = null
    private var pendingCallPermissionNeedsCamera = false
    private var pendingNotificationPermission = false
    private var pendingFullScreenCallAccessResult: MethodChannel.Result? = null
    private var fullScreenSettingsInProgress = false

    // WANTED_PERMISSION_REQUEST
    private val wantedPermissionRequestCode = 7303
    private var pendingWantedModeResult: MethodChannel.Result? = null
    private val wantedModeStartupHandler = Handler(Looper.getMainLooper())
    private var wantedModeStartupTimeout: Runnable? = null

    private lateinit var wantedModeChannel: MethodChannel
    private lateinit var wantedModeNavigationChannel: MethodChannel
    private val wantedWipePollHandler = Handler(Looper.getMainLooper())
    private var wantedWipeSignalSent = false

    private val wantedWipePoll: Runnable by lazy {
        object : Runnable {
            override fun run() {
                if (!WantedModeWipeState.hasPending(applicationContext)) {
                    wantedWipeSignalSent = false
                    wantedWipePollHandler.postDelayed(this, 500L)
                    return
                }

                if (!::wantedModeChannel.isInitialized || wantedWipeSignalSent) {
                    wantedWipePollHandler.postDelayed(this, 500L)
                    return
                }

                wantedWipeSignalSent = true
                wantedModeChannel.invokeMethod(
                    "wantedModeWipeRequested",
                    null,
                    object : MethodChannel.Result {
                        override fun success(result: Any?) {
                            // Flutter го извршува бришењето и потоа ја рестартира Activity.
                        }

                        override fun error(
                            errorCode: String,
                            errorMessage: String?,
                            errorDetails: Any?
                        ) {
                            wantedWipeSignalSent = false
                            wantedWipePollHandler.postDelayed(
                                wantedWipePoll,
                                500L
                            )
                        }

                        override fun notImplemented() {
                            wantedWipeSignalSent = false
                            wantedWipePollHandler.postDelayed(
                                wantedWipePoll,
                                500L
                            )
                        }
                    }
                )
            }
        }
    }

    private lateinit var pushChannel: MethodChannel

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        callProximityController =
            ecc.stellar.app.calls.StellarCallProximityController(applicationContext)

        window.setFlags(
            WindowManager.LayoutParams.FLAG_SECURE,
            WindowManager.LayoutParams.FLAG_SECURE
        )

        // Notification action PendingIntents can cold-start the activity
        // after Android has recreated the app process.
        deliverIntent(intent)
    }

    override fun onDestroy() {
        if (::callProximityController.isInitialized) {
            callProximityController.release()
        }
        super.onDestroy()
    }

    override fun configureFlutterEngine(
        flutterEngine: FlutterEngine
    ) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "stellar/blocked_calls")
            .setMethodCallHandler { call, result ->
                if (call.method == "replace" && call.arguments is List<*>) {
                    val peers = (call.arguments as List<*>).filterIsInstance<String>()
                    if (BlockedCallers.replace(applicationContext, peers)) result.success(null)
                    else result.error("SAVE_FAILED", "Could not save blocked callers", null)
                } else result.notImplemented()
            }
        pushChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, FOREGROUND_PUSH_CHANNEL)
        pushChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "showMessageNotification" -> {
                    val messageKey = call.arguments as? String
                    if (messageKey.isNullOrBlank()) {
                        result.error("INVALID_MESSAGE_KEY", "Missing message key", null)
                    } else {
                        result.success(
                            StellarNativePush.post(applicationContext, pushChannel, messageKey)
                        )
                    }
                }
                "requestNotificationPermission" -> requestNotificationPermission(result)
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "ecc.stellar.app/proximity"
        ).setMethodCallHandler { call, result ->
            if (call.method != "setEnabled") {
                result.notImplemented()
            } else {
                val enabled = call.argument<Boolean>("enabled") == true
                result.success(callProximityController.setEnabled(enabled))
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "ecc.stellar.app/group_calls"
        ).also { groupChannel = it }.setMethodCallHandler { call, result ->
            val roomId = call.argument<String>("roomId").orEmpty()
            val manager = ecc.stellar.app.calls.StellarGroupCallManager
            when (call.method) {
                "startGroupForeground", "stopGroupForeground" -> {
                    if (!Regex("[0-9a-f]{32}").matches(roomId)) {
                        result.error("INVALID_GROUP_ROOM", "Invalid room ID", null)
                    } else {
                        val starting = call.method == "startGroupForeground"
                        val serviceIntent = Intent(
                            this@MainActivity,
                            ecc.stellar.app.calls.StellarGroupCallForegroundService::class.java
                        ).apply {
                            action = if (starting)
                                ecc.stellar.app.calls.StellarGroupCallForegroundService.START
                            else ecc.stellar.app.calls.StellarGroupCallForegroundService.STOP
                            putExtra(ecc.stellar.app.calls.StellarGroupCallForegroundService.ROOM, roomId)
                            putExtra(ecc.stellar.app.calls.StellarGroupCallForegroundService.VIDEO,
                                call.argument<Boolean>("video") == true)
                        }
                        try {
                            if (starting && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                startForegroundService(serviceIntent)
                            } else {
                                startService(serviceIntent)
                            }
                            // A successful dispatch is not confirmation of service startup.
                            result.success(true)
                        } catch (_: Exception) {
                            result.error("GROUP_FOREGROUND_DISPATCH_FAILED",
                                "Unable to dispatch group foreground service", null)
                        }
                    }
                }
                "takeGroupActions" -> {
                    val actions = pendingGroupActions.values.toList()
                    pendingGroupActions.clear()
                    result.success(actions)
                }
                "registerVerifiedInvitation" -> {
                    val registered = manager.registerVerifiedInvitation(applicationContext, roomId)
                    if (registered) {
                        ecc.stellar.app.calls.StellarGroupCallNotification.show(applicationContext, roomId)
                    }
                    result.success(registered)
                }
                "consumeInvitation" -> {
                    val consumed = manager.consumeInvitation(applicationContext, roomId)
                    ecc.stellar.app.calls.StellarGroupCallNotification.cancel(applicationContext, roomId)
                    result.success(consumed)
                }
                "dismissInvitation" -> {
                    manager.dismiss(applicationContext, roomId)
                    ecc.stellar.app.calls.StellarGroupCallNotification.cancel(applicationContext, roomId)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
        shareChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            SHARE_CHANNEL
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "takePendingSharedContent" -> result.success(takePendingSharedContent())
                    else -> result.notImplemented()
                }
            }
        }
        callActionHandlerReady = false

        callChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CHANNEL
        ).also { channel ->
            channel.setMethodCallHandler { call: MethodCall, result ->
                when (call.method) {
                    "requestCallPermissions" -> requestCallPermissions(
                        video = call.argument<Boolean>("video") == true,
                        result = result,
                    )
                    "requestFullScreenCallAccess" -> requestFullScreenCallAccess(result)
                    "getIncomingCallUiAccessState" -> result.success(
                        incomingCallUiAccessState()
                    )
                    "openIncomingCallUiAccessSettings" ->
                        openIncomingCallUiAccessSettings(result)
                    "isExternalCallActive" -> {
                        result.success(
                            ecc.stellar.app.calls.StellarExternalCallPolicy
                                .isExternalCallActive(this@MainActivity)
                        )
                    }
                    METHOD_SET_CALL_ACTION_HANDLER_READY -> {
                        val pending = takePendingCallAction()
                        callActionHandlerReady = true
                        result.success(pending)
                    }
                    "presentVerifiedCall" -> {
                        val wake = StellarCallWake.parse(mapOf(
                            "type" to "call",
                            "callId" to call.argument<String>("callId").orEmpty(),
                            "from" to call.argument<String>("remoteNickname").orEmpty(),
                            "kind" to call.argument<String>("kind").orEmpty(),
                            "chatId" to call.argument<String>("chatId").orEmpty()
                        ))
                        val sentAt = call.argument<Number>("sentAt")?.toLong()
                        result.success(if (wake != null && sentAt != null && sentAt > 0L)
                            ecc.stellar.app.calls.StellarCallManager.present(applicationContext, wake, sentAt)
                            else null)
                    }
                    METHOD_SET_CALL_ACTIVE -> {
                        val callId = call.argument<String>("callId").orEmpty()
                        if (callId.isBlank()) {
                            result.success(false)
                        } else {
                            result.success(
                                ecc.stellar.app.calls.StellarCallManager
                                    .setCallActive(this@MainActivity, callId)
                            )
                        }
                    }

                    METHOD_SET_CALL_ENDED -> {
                        val callId = call.argument<String>("callId").orEmpty()
                        if (callId.isBlank()) {
                            result.success(false)
                        } else {
                            result.success(
                                ecc.stellar.app.calls.StellarCallManager
                                    .setCallEnded(this@MainActivity, callId)
                            )
                        }
                    }

                    METHOD_START_OUTGOING_CALL_FOREGROUND -> {
                        val callId = call.argument<String>("callId").orEmpty()
                        val remote = call.argument<String>("remoteNickname").orEmpty()
                        val kind = call.argument<String>("kind").orEmpty()
                        if (callId.isBlank() || remote.isBlank() ||
                            (kind != "voice" && kind != "video")
                        ) {
                            result.success(false)
                        } else {
                            val serviceIntent = Intent(
                                this@MainActivity,
                                ecc.stellar.app.calls.StellarCallForegroundService::class.java
                            ).apply {
                                action = ecc.stellar.app.calls.StellarCallForegroundService.ACTION_START
                                putExtra(ecc.stellar.app.calls.StellarCallForegroundService.EXTRA_CALL_ID, callId)
                                putExtra(ecc.stellar.app.calls.StellarCallForegroundService.EXTRA_REMOTE_NICKNAME, remote)
                                putExtra(ecc.stellar.app.calls.StellarCallForegroundService.EXTRA_CALL_KIND, kind)
                            }
                            try {
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                    startForegroundService(serviceIntent)
                                } else {
                                    startService(serviceIntent)
                                }
                                result.success(true)
                            } catch (_: Exception) {
                                result.success(false)
                            }
                        }
                    }

                    METHOD_STOP_OUTGOING_CALL_FOREGROUND -> {
                        val callId = call.argument<String>("callId").orEmpty()
                        if (callId.isBlank()) {
                            result.success(false)
                        } else {
                            try {
                                ecc.stellar.app.calls.StellarCallForegroundService
                                    .stopForCall(this@MainActivity, callId)
                                result.success(true)
                            } catch (_: Exception) {
                                result.success(false)
                            }
                        }
                    }

                    METHOD_START_OUTGOING_RINGBACK -> {
                        val callId = call.argument<String>("callId").orEmpty()
                        if (callId.isBlank()) {
                            result.success(null)
                        } else {
                            ecc.stellar.app.calls.StellarCallAudio
                                .startOutgoingRingback(this@MainActivity, callId)
                            result.success(null)
                        }
                    }

                    METHOD_STOP_CALL_RINGTONE -> {
                        val callId = call.argument<String>("callId").orEmpty()
                        if (callId.isBlank()) {
                            result.success(null)
                        } else {
                            ecc.stellar.app.calls.StellarCallManager.silence(applicationContext, callId)
                            result.success(null)
                        }
                    }

                    else -> result.notImplemented()
                }
            }
        }

        // WANTED_MODE_METHOD_CHANNEL_V1
        wantedModeEventMonitor = WantedModeEventMonitor.getInstance(applicationContext)
        wantedModeChallengeStore = WantedModeChallengeStore(applicationContext)

        wantedModeChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            WANTED_MODE_CHANNEL
        )

        wantedModeNavigationChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            WANTED_NAVIGATION_CHANNEL
        )

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            EDGE_CHANNEL
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "getState" -> result.success(
                    StellarEdgeLighting.state(applicationContext)
                )
                "setEnabled" -> {
                    val desired = call.argument<Boolean>("enabled") == true
                    result.success(
                        StellarEdgeLighting.setEnabled(applicationContext, desired)
                    )
                }
                "openPermissionSettings" -> {
                    if (!StellarEdgeLighting.supported()) {
                        result.success(false)
                    } else {
                        try {
                            startActivity(Intent(
                                Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                                Uri.parse("package:$packageName")
                            ))
                            result.success(true)
                        } catch (error: Throwable) {
                            result.error(
                                "EDGE_PERMISSION_SETTINGS_UNAVAILABLE",
                                "Cannot open Android overlay permission settings",
                                null
                            )
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }

        wantedModeChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "hasPendingLocalWipe" -> {
                    result.success(
                        WantedModeWipeState.hasPending(applicationContext)
                    )
                }

                // Flutter calls this only after Directory has verified a
                // revoked Guard identity with its old Signal key. Persist
                // the marker before the first destructive filesystem write;
                // the existing startup path retries interrupted wipes.
                "requestVerifiedGuardWipe" -> {
                    if (!WantedModeWipeState.request(applicationContext)) {
                        result.error(
                            "GUARD_WIPE_MARKER_FAILED",
                            "Unable to persist verified Guard wipe request.",
                            null
                        )
                    } else {
                        result.success(true)
                    }
                }

                "setWipeEnabled" -> {
                    val enabled = call.argument<Boolean>("enabled") == true
                    result.success(
                        WantedModeWipeState.setEnabled(
                            applicationContext,
                            enabled
                        )
                    )
                }

                "completeLocalWipe" -> {
                    val completed =
                        WantedModeWipeState.complete(applicationContext)

                    if (!completed) {
                        result.error(
                            "WIPE_PREFS_CLEAR_FAILED",
                            "Local preference cleanup did not complete.",
                            null
                        )
                    } else {
                        stopService(
                            Intent(
                                this@MainActivity,
                                WantedModeForegroundService::class.java
                            )
                        )

                        result.success(true)

                        wantedModeStartupHandler.postDelayed({
                            val launch = packageManager
                                .getLaunchIntentForPackage(packageName)

                            if (launch != null) {
                                launch.addFlags(
                                    Intent.FLAG_ACTIVITY_NEW_TASK or
                                        Intent.FLAG_ACTIVITY_CLEAR_TASK
                                )
                                startActivity(launch)
                            }
                        }, 150L)
                    }
                }

                "startMonitoring" -> {
                    if (pendingWantedModeResult != null) {
                        result.error(
                            "WANTED_REQUEST_IN_PROGRESS",
                            "Wanted Mode permission or service startup is already pending.",
                            null
                        )
                    } else {
                        pendingWantedModeResult = result

                        if (
                            Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                            checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) !=
                                PackageManager.PERMISSION_GRANTED
                        ) {
                            requestPermissions(
                                arrayOf(Manifest.permission.BLUETOOTH_CONNECT),
                                wantedPermissionRequestCode
                            )
                        } else {
                            startWantedModeService()
                        }
                    }
                }

                "stopMonitoring" -> {
                    val stopped = wantedModeEventMonitor.stop()
                    stopService(
                        Intent(
                            this@MainActivity,
                            WantedModeForegroundService::class.java
                        )
                    )
                    result.success(stopped)
                }

                "isMonitoringEnabled" ->
                    result.success(wantedModeEventMonitor.isEnabled())

                "getMonitoringHealth" ->
                    result.success(wantedModeEventMonitor.getMonitoringHealth())

                "getEvents" ->
                    result.success(wantedModeEventMonitor.readAudit())

                "isChallengeStoreCorrupted" ->
                    result.success(wantedModeChallengeStore.isCorrupted())

                "getPendingChallenges" -> {
                    val challenges = wantedModeChallengeStore.getPending().map {
                        mapOf(
                            "id" to it.id,
                            "category" to it.category,
                            "action" to it.action,
                            "createdAtMillis" to it.createdAtMillis,
                            "deadlineMillis" to it.deadlineMillis,
                            "remainingMillis" to wantedModeChallengeStore.remainingMillis(it),
                            "expired" to it.expired
                        )
                    }
                    result.success(challenges)
                }

                "getExpiredChallenges" -> {
                    val challenges = wantedModeChallengeStore.getExpired().map {
                        mapOf(
                            "id" to it.id,
                            "category" to it.category,
                            "action" to it.action,
                            "createdAtMillis" to it.createdAtMillis,
                            "deadlineMillis" to it.deadlineMillis,
                            "recoveredFromReboot" to it.recoveredFromReboot,
                            "expired" to it.expired
                        )
                    }
                    result.success(challenges)
                }

                "resolveChallenge" -> {
                    val id = call.argument<String>("id")
                    result.success(
                        id != null && wantedModeChallengeStore.resolve(id)
                    )
                }

                "acknowledgeExpiredChallenge" -> {
                    val id = call.argument<String>("id")
                    result.success(
                        id != null && wantedModeChallengeStore.acknowledgeExpired(id)
                    )
                }

                "takePendingWantedSecurityNavigation" -> {
                    val prefs = getSharedPreferences(
                        WANTED_NAV_PREFS,
                        Context.MODE_PRIVATE
                    )
                    val pending = prefs.getBoolean(
                        PREF_PENDING_SECURITY_NAVIGATION,
                        false
                    )
                    val challengeId = prefs.getString(
                        PREF_PENDING_SECURITY_CHALLENGE_ID,
                        null
                    )
                    prefs.edit()
                        .remove(PREF_PENDING_SECURITY_NAVIGATION)
                        .remove(PREF_PENDING_SECURITY_CHALLENGE_ID)
                        .commit()
                    result.success(mapOf(
                        "pending" to pending,
                        "challengeId" to (challengeId ?: "")
                    ))
                }

                else -> result.notImplemented()
            }
        }

        deliverIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        if (::pushChannel.isInitialized) StellarNativePush.resume(pushChannel)
        if (fullScreenSettingsInProgress) {
            fullScreenSettingsInProgress = false
            pendingFullScreenCallAccessResult?.success(
                getSystemService(NotificationManager::class.java)
                    .canUseFullScreenIntent(),
            )
            pendingFullScreenCallAccessResult = null
        }
        if (::callProximityController.isInitialized) {
            callProximityController.onActivityResumed()
        }
        StellarEdgeLighting.setAppForeground(true)
        wantedWipePollHandler.removeCallbacks(wantedWipePoll)
        wantedWipePollHandler.post(wantedWipePoll)
    }

    override fun onPause() {
        if (::pushChannel.isInitialized) StellarNativePush.pause(pushChannel)
        if (::callProximityController.isInitialized) {
            callProximityController.onActivityPaused()
        }
        StellarEdgeLighting.setAppForeground(false)
        wantedWipePollHandler.removeCallbacks(wantedWipePoll)
        wantedWipeSignalSent = false
        super.onPause()
    }

    private fun requestCallPermissions(
        video: Boolean,
        result: MethodChannel.Result,
    ) {
        if (pendingSystemPermissionResult != null) {
            result.error(
                "SYSTEM_PERMISSION_REQUEST_IN_PROGRESS",
                "A permission request is already running.",
                null,
            )
            return
        }

        val missing = mutableListOf<String>()
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) missing.add(Manifest.permission.RECORD_AUDIO)
        if (video && checkSelfPermission(Manifest.permission.CAMERA) !=
            PackageManager.PERMISSION_GRANTED
        ) missing.add(Manifest.permission.CAMERA)

        if (missing.isEmpty()) {
            result.success(callPermissionState(video))
            return
        }

        pendingSystemPermissionResult = result
        pendingCallPermissionNeedsCamera = video
        pendingNotificationPermission = false
        try {
            requestPermissions(missing.toTypedArray(), SYSTEM_PERMISSION_REQUEST_CODE)
        } catch (error: Exception) {
            pendingSystemPermissionResult = null
            result.error("CALL_PERMISSION_REQUEST_FAILED", error.message, null)
        }
    }

    private fun callPermissionState(video: Boolean): Map<String, Boolean> = mapOf(
        "microphoneGranted" to (
            checkSelfPermission(Manifest.permission.RECORD_AUDIO) ==
                PackageManager.PERMISSION_GRANTED
            ),
        "cameraGranted" to (!video || checkSelfPermission(Manifest.permission.CAMERA) ==
            PackageManager.PERMISSION_GRANTED),
    )

    private fun requestNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 33 ||
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
                PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }

        val prefs = getSharedPreferences(PERMISSION_PREFS, Context.MODE_PRIVATE)
        if (prefs.getBoolean(PREF_NOTIFICATION_PERMISSION_REQUESTED, false)) {
            result.success(false)
            return
        }
        if (pendingSystemPermissionResult != null) {
            result.error(
                "SYSTEM_PERMISSION_REQUEST_IN_PROGRESS",
                "A permission request is already running.",
                null,
            )
            return
        }

        pendingSystemPermissionResult = result
        pendingNotificationPermission = true
        try {
            requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                SYSTEM_PERMISSION_REQUEST_CODE,
            )
        } catch (error: Exception) {
            pendingSystemPermissionResult = null
            pendingNotificationPermission = false
            result.error("NOTIFICATION_PERMISSION_REQUEST_FAILED", error.message, null)
        }
    }

    private fun incomingCallUiAccessState(): Map<String, Boolean> {
        val notificationManager = getSystemService(NotificationManager::class.java)
        val fullScreenSupported = Build.VERSION.SDK_INT >= 34
        val fullScreenAllowed = !fullScreenSupported ||
            notificationManager.canUseFullScreenIntent()
        val callChannelImportance =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                notificationManager.getNotificationChannel(
                    ecc.stellar.app.calls.StellarIncomingCallNotification.CHANNEL_ID
                )?.importance
            } else {
                null
            }
        val callChannelEnabled = callChannelImportance == null ||
            callChannelImportance >= NotificationManager.IMPORTANCE_HIGH
        val notificationsEnabled = notificationManager.areNotificationsEnabled()

        return mapOf(
            "notificationsEnabled" to notificationsEnabled,
            "callChannelEnabled" to callChannelEnabled,
            "fullScreenIntentAllowed" to fullScreenAllowed,
            "ready" to (
                notificationsEnabled &&
                    callChannelEnabled &&
                    fullScreenAllowed
                ),
        )
    }

    private fun openIncomingCallUiAccessSettings(result: MethodChannel.Result) {
        val notificationManager = getSystemService(NotificationManager::class.java)
        val fullScreenSupported = Build.VERSION.SDK_INT >= 34
        val fullScreenAllowed = !fullScreenSupported ||
            notificationManager.canUseFullScreenIntent()
        val callChannelImportance =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                notificationManager.getNotificationChannel(
                    ecc.stellar.app.calls.StellarIncomingCallNotification.CHANNEL_ID
                )?.importance
            } else {
                null
            }
        val callChannelEnabled = callChannelImportance == null ||
            callChannelImportance >= NotificationManager.IMPORTANCE_HIGH

        val settingsIntent = when {
            !notificationManager.areNotificationsEnabled() ->
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                    putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                }
            !callChannelEnabled && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O ->
                Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS).apply {
                    putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                    putExtra(
                        Settings.EXTRA_CHANNEL_ID,
                        ecc.stellar.app.calls.StellarIncomingCallNotification.CHANNEL_ID,
                    )
                }
            !fullScreenAllowed && Build.VERSION.SDK_INT >= 34 ->
                Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT).apply {
                    data = Uri.parse("package:$packageName")
                }
            else -> null
        }

        if (settingsIntent == null) {
            result.success(true)
            return
        }

        try {
            startActivity(settingsIntent)
            result.success(true)
        } catch (error: Exception) {
            result.error(
                "INCOMING_CALL_SETTINGS_FAILED",
                error.message,
                null,
            )
        }
    }

    private fun requestFullScreenCallAccess(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 34) {
            result.success(true)
            return
        }

        val manager = getSystemService(
            NotificationManager::class.java
        )

        if (manager.canUseFullScreenIntent()) {
            result.success(true)
            return
        }

        if (pendingFullScreenCallAccessResult != null) {
            result.error(
                "FULL_SCREEN_ACCESS_REQUEST_IN_PROGRESS",
                "Full-screen call access is already being requested.",
                null,
            )
            return
        }

        val prefs = getSharedPreferences(
            PERMISSION_PREFS,
            Context.MODE_PRIVATE
        )

        if (!prefs.getBoolean(PREF_FULL_SCREEN_SETTINGS_OPENED, false)) {
            prefs.edit()
                .putBoolean(PREF_FULL_SCREEN_SETTINGS_OPENED, true)
                .apply()

            try {
                pendingFullScreenCallAccessResult = result
                fullScreenSettingsInProgress = true
                startActivity(
                    Intent(
                        Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT
                    ).setData(Uri.parse("package:$packageName"))
                )
            } catch (error: Exception) {
                fullScreenSettingsInProgress = false
                pendingFullScreenCallAccessResult = null
                result.error(
                    "FULL_SCREEN_SETTINGS_FAILED",
                    error.message,
                    null
                )
                return
            }
        }

        if (!fullScreenSettingsInProgress) {
            result.success(manager.canUseFullScreenIntent())
        }
    }

    private fun startWantedModeService() {
        val methodResult = pendingWantedModeResult ?: return

        val receiver = object : ResultReceiver(Handler(Looper.getMainLooper())) {
            override fun onReceiveResult(
                resultCode: Int,
                resultData: Bundle?
            ) {
                if (pendingWantedModeResult !== methodResult) return

                wantedModeStartupTimeout?.let {
                    wantedModeStartupHandler.removeCallbacks(it)
                }
                wantedModeStartupTimeout = null
                pendingWantedModeResult = null

                if (resultCode == RESULT_OK) {
                    methodResult.success(true)
                } else {
                    methodResult.error(
                        "WANTED_MONITOR_START_FAILED",
                        resultData?.getString("error")
                            ?: "Foreground service could not start event monitoring.",
                        null
                    )
                }
            }
        }

        val timeout = Runnable {
            if (pendingWantedModeResult === methodResult) {
                pendingWantedModeResult = null
                wantedModeStartupTimeout = null

                // Fail closed: stop monitoring if startup was not confirmed.
                wantedModeEventMonitor.stop()
                stopService(
                    Intent(
                        this@MainActivity,
                        WantedModeForegroundService::class.java
                    )
                )

                methodResult.error(
                    "WANTED_SERVICE_START_TIMEOUT",
                    "Wanted Mode service did not confirm startup within 15 seconds.",
                    null
                )
            }
        }
        wantedModeStartupTimeout = timeout
        wantedModeStartupHandler.postDelayed(timeout, 15000)

        val serviceIntent = Intent(
            this,
            WantedModeForegroundService::class.java
        ).putExtra(
            WantedModeForegroundService.EXTRA_RESULT_RECEIVER,
            receiver
        )

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(serviceIntent)
            } else {
                startService(serviceIntent)
            }
        } catch (error: Exception) {
            if (pendingWantedModeResult === methodResult) {
                wantedModeStartupTimeout?.let {
                    wantedModeStartupHandler.removeCallbacks(it)
                }
                wantedModeStartupTimeout = null
                pendingWantedModeResult = null
                methodResult.error(
                    "WANTED_SERVICE_START_FAILED",
                    error.message,
                    null
                )
            }
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(
            requestCode,
            permissions,
            grantResults
        )

        if (requestCode == SYSTEM_PERMISSION_REQUEST_CODE) {
            if (pendingNotificationPermission) {
                getSharedPreferences(PERMISSION_PREFS, Context.MODE_PRIVATE)
                    .edit()
                    .putBoolean(PREF_NOTIFICATION_PERMISSION_REQUESTED, true)
                    .apply()
                pendingSystemPermissionResult?.success(
                    Build.VERSION.SDK_INT < 33 ||
                        checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
                            PackageManager.PERMISSION_GRANTED,
                )
            } else {
                pendingSystemPermissionResult?.success(
                    callPermissionState(pendingCallPermissionNeedsCamera),
                )
            }
            pendingSystemPermissionResult = null
            pendingNotificationPermission = false
            pendingCallPermissionNeedsCamera = false
            return
        }

        if (requestCode != wantedPermissionRequestCode) return

        if (grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        ) {
            startWantedModeService()
        } else {
            val pending = pendingWantedModeResult
            pendingWantedModeResult = null
            pending?.error(
                "BLUETOOTH_PERMISSION_DENIED",
                "Bluetooth permission is required to enable Wanted Mode monitoring.",
                null
            )
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        deliverIntent(intent)
    }

    private fun storeIncomingShare(intent: Intent) {
        val items = org.json.JSONArray()
        val uris = mutableListOf<Uri>()
        val clip = intent.clipData
        if (clip != null) {
            for (index in 0 until clip.itemCount) {
                clip.getItemAt(index).uri?.let { uris.add(it) }
            }
        }

        val stream = intent.extras?.get(Intent.EXTRA_STREAM)
        when (stream) {
            is Uri -> uris.add(stream)
            is ArrayList<*> -> stream.filterIsInstance<Uri>().forEach { uris.add(it) }
        }

        val uniqueUris = uris.distinctBy { it.toString() }.take(MAX_SHARED_ITEMS)
        val inbox = java.io.File(cacheDir, "stellar_share_inbox")
        if (!inbox.exists()) inbox.mkdirs()
        val staleCutoff = System.currentTimeMillis() - 24L * 60L * 60L * 1000L
        inbox.listFiles()?.filter { it.lastModified() < staleCutoff }
            ?.forEach { it.delete() }

        for (uri in uniqueUris) {
            val displayName = sharedDisplayName(uri)
            val mimeType = contentResolver.getType(uri)
                ?: intent.type
                ?: "application/octet-stream"
            val output = java.io.File(inbox, java.util.UUID.randomUUID().toString())
            try {
                val input = contentResolver.openInputStream(uri)
                    ?: throw java.io.IOException("Could not open shared file")
                var copied = 0L
                input.use { source ->
                    java.io.FileOutputStream(output).use { destination ->
                        val buffer = ByteArray(16 * 1024)
                        while (true) {
                            val count = source.read(buffer)
                            if (count < 0) break
                            copied += count
                            if (copied > MAX_SHARED_FILE_BYTES) {
                                throw java.io.IOException("File exceeds the 8 MB attachment limit")
                            }
                            destination.write(buffer, 0, count)
                        }
                    }
                }
                items.put(org.json.JSONObject()
                    .put("name", displayName)
                    .put("path", output.absolutePath)
                    .put("mimeType", mimeType))
            } catch (error: Throwable) {
                output.delete()
                items.put(org.json.JSONObject()
                    .put("name", displayName)
                    .put("mimeType", mimeType)
                    .put("error", error.message ?: "Could not read shared file"))
            }
        }

        val sharedText = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)
            ?.toString()
            ?.trim()
            ?.take(10000)
        if (!sharedText.isNullOrEmpty() && items.length() < MAX_SHARED_ITEMS) {
            items.put(org.json.JSONObject()
                .put("name", "Shared text")
                .put("mimeType", "text/plain")
                .put("text", sharedText))
        }
        if (items.length() == 0) {
            items.put(org.json.JSONObject()
                .put("name", "Shared content")
                .put("mimeType", intent.type ?: "application/octet-stream")
                .put("error", "No readable shared content was provided"))
        }

        val preferences = getSharedPreferences(SHARE_PREFS, Context.MODE_PRIVATE)
        val existing = preferences.getString(PREF_PENDING_SHARED_CONTENT, null)
        val combined = org.json.JSONArray()
        if (!existing.isNullOrBlank()) {
            try {
                val previous = org.json.JSONArray(existing)
                for (index in 0 until previous.length()) {
                    if (combined.length() >= MAX_SHARED_ITEMS) break
                    combined.put(previous.get(index))
                }
            } catch (_: Throwable) {
                // Replace corrupted pending share metadata with this request.
            }
        }
        for (index in 0 until items.length()) {
            if (combined.length() >= MAX_SHARED_ITEMS) break
            combined.put(items.get(index))
        }
        preferences.edit()
            .putString(PREF_PENDING_SHARED_CONTENT, combined.toString())
            .commit()
        shareChannel?.invokeMethod("sharedContentAvailable", null)
    }

    private fun sharedDisplayName(uri: Uri): String {
        var name: String? = null
        try {
            contentResolver.query(
                uri,
                arrayOf(android.provider.OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val index = cursor.getColumnIndex(
                        android.provider.OpenableColumns.DISPLAY_NAME
                    )
                    if (index >= 0) name = cursor.getString(index)
                }
            }
        } catch (_: Throwable) {
            // Use the URI's final path segment as a readable fallback.
        }
        val candidate = name?.takeIf { it.isNotBlank() }
            ?: uri.lastPathSegment
            ?: "Shared file"
        return candidate
            .replace(Regex("[\\\\/:*?\"<>|\\p{Cntrl}]"), "_")
            .take(120)
            .ifBlank { "Shared file" }
    }

    private fun takePendingSharedContent(): List<Map<String, String>> {
        val preferences = getSharedPreferences(SHARE_PREFS, Context.MODE_PRIVATE)
        val pending = preferences.getString(PREF_PENDING_SHARED_CONTENT, null)
            ?: return emptyList()
        preferences.edit().remove(PREF_PENDING_SHARED_CONTENT).commit()
        return try {
            val array = org.json.JSONArray(pending)
            (0 until array.length()).mapNotNull { index ->
                val item = array.optJSONObject(index) ?: return@mapNotNull null
                val values = linkedMapOf<String, String>()
                listOf("name", "path", "mimeType", "text", "error").forEach { key ->
                    val value = item.optString(key, "")
                    if (value.isNotEmpty()) values[key] = value
                }
                values
            }
        } catch (_: Throwable) {
            emptyList()
        }
    }

    private fun takePendingCallAction(): HashMap<String, Any?>? {
        val prefs = getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val pendingJson = prefs.getString(PREF_PENDING_ACTION, null) ?: return null

        return try {
            val pending = org.json.JSONObject(pendingJson)
            val payload = hashMapOf<String, Any?>(
                "action" to pending.optString("action", null),
                "callId" to pending.optString("callId", null),
                "remoteNickname" to pending.optString("remoteNickname", null),
                "kind" to pending.optString("kind", null),
                "chatId" to pending.optString("chatId", null)
            )
            prefs.edit().remove(PREF_PENDING_ACTION).apply()
            payload
        } catch (_: Throwable) {
            prefs.edit().remove(PREF_PENDING_ACTION).apply()
            null
        }
    }

    private fun deliverIntent(intent: Intent?) {
        if (intent?.hasExtra("google.message_id") == true) {
            StellarNativePush.opened(intent.getStringExtra("wakeId"))
        }
        if (intent?.action == Intent.ACTION_SEND ||
            intent?.action == Intent.ACTION_SEND_MULTIPLE) {
            storeIncomingShare(intent)
            return
        }

        val groupRoom = intent?.getStringExtra("stellar.group.roomId")
        val groupAction = intent?.getStringExtra("stellar.group.action")
        if (groupRoom != null || groupAction != null) {
            if (groupRoom != null && Regex("[0-9a-f]{32}").matches(groupRoom) &&
                (groupAction == "join" || groupAction == "decline") &&
                intent?.dataString == "stellar-group-action://invitation/$groupRoom/$groupAction" &&
                ecc.stellar.app.calls.StellarGroupCallManager.consumeActionToken(
                    applicationContext, groupRoom, intent?.getStringExtra("stellar.group.token"))) {
                if (pendingGroupActions.size < 4) {
                    pendingGroupActions.putIfAbsent(groupRoom, mapOf(
                        "roomId" to groupRoom, "action" to groupAction
                    ))
                    groupChannel?.invokeMethod("groupActionsAvailable", null)
                }
            }
            intent?.removeExtra("stellar.group.roomId")
            intent?.removeExtra("stellar.group.action")
            intent?.removeExtra("stellar.group.token")
            return
        }
        if (intent?.action == OPEN_WANTED_SECURITY_ACTION) {
            val challengeId = intent.getStringExtra(
                WantedModeForegroundService.EXTRA_CHALLENGE_ID
            )
            getSharedPreferences(
                WANTED_NAV_PREFS,
                Context.MODE_PRIVATE
            ).edit()
                .putBoolean(PREF_PENDING_SECURITY_NAVIGATION, true)
                .putString(PREF_PENDING_SECURITY_CHALLENGE_ID, challengeId)
                .commit()

            if (::wantedModeNavigationChannel.isInitialized) {
                wantedModeNavigationChannel.invokeMethod("openSecurity", null)
            }
            return
        }

        if (intent?.action != CALL_ACTION) {
            return
        }

        val payload = hashMapOf<String, Any?>(
            "action" to intent.getStringExtra("callAction"),
            "callId" to intent.getStringExtra("stellar.call.id"),
            "remoteNickname" to intent.getStringExtra("stellar.call.remote"),
            "kind" to intent.getStringExtra("stellar.call.kind"),
            "chatId" to intent.getStringExtra("stellar.call.chat")
        )

        // configureFlutterEngine and onCreate may receive the same launch Intent.
        // The pending action below is the sole owner until Dart is listening.
        intent.action = null
        intent.removeExtra("callAction")
        val pendingJson = org.json.JSONObject().apply {
            put("action", payload["action"])
            put("callId", payload["callId"])
            put("remoteNickname", payload["remoteNickname"])
            put("kind", payload["kind"])
            put("chatId", payload["chatId"])
        }.toString()

        val channel = callChannel

        if (channel == null || !callActionHandlerReady) {
            getSharedPreferences(
                PREFS_NAME,
                Context.MODE_PRIVATE
            ).edit()
                .putString(PREF_PENDING_ACTION, pendingJson)
                .apply()
            return
        }

        channel.invokeMethod(
            METHOD_INCOMING_ACTION,
            payload
        )
    }
}

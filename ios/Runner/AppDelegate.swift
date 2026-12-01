import UIKit
import Flutter
import LocalAuthentication
import UserNotifications
import AVFoundation
import flutter_local_notifications
import CallKit
import PushKit

@main
@objc class AppDelegate: FlutterAppDelegate {

  private var privacyBlurView: UIVisualEffectView?
  private var wantedModeChannel: FlutterMethodChannel?
  private var protectedDataObservers: [NSObjectProtocol] = []
  private let wantedModeEnabledKey = "stellar.wantedMode.enabled"
  private let wantedModePendingLockKey = "stellar.wantedMode.pendingProtectedDataLock"
  private var callChannel: FlutterMethodChannel?
  private var groupCallsChannel: FlutterMethodChannel?
  private var voipChannel: FlutterMethodChannel?
  private var shareChannel: FlutterMethodChannel?
  private var callProvider: CXProvider?
  private var pushRegistry: PKPushRegistry?
  private var voipToken: String?
  private var callActionHandlerReady = false
  private var pendingCallActions: [[String: Any]] = []
  private var pendingGroupActions: [[String: Any]] = []
  private var callPayloadByUUID: [UUID: [String: Any]] = [:]
  private var callUUIDById: [String: UUID] = [:]

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    FlutterLocalNotificationsPlugin.setPluginRegistrantCallback { registry in
      GeneratedPluginRegistrant.register(with: registry)
    }
    GeneratedPluginRegistrant.register(with: self)
    let launched = super.application(application, didFinishLaunchingWithOptions: launchOptions)
    UNUserNotificationCenter.current().delegate =
        self as? UNUserNotificationCenterDelegate
    if let controller = window?.rootViewController as? FlutterViewController {
      let calls = FlutterMethodChannel(
        name: "ecc.stellar.app/calls",
        binaryMessenger: controller.binaryMessenger
      )
      callChannel = calls
      calls.setMethodCallHandler { [weak self] call, result in
        self?.handleCallPlatformMethod(call, result: result)
      }

      let groupCalls = FlutterMethodChannel(
        name: "ecc.stellar.app/group_calls",
        binaryMessenger: controller.binaryMessenger
      )
      groupCallsChannel = groupCalls
      groupCalls.setMethodCallHandler { [weak self] call, result in
        guard let self = self else {
          result(FlutterError(code: "UNAVAILABLE", message: "App delegate unavailable", details: nil))
          return
        }
        if call.method == "takeGroupActions" {
          let actions = self.pendingGroupActions
          self.pendingGroupActions.removeAll()
          result(actions)
        } else if call.method == "stopGroupForeground" ||
                    call.method == "dismissInvitation" {
          if let roomId = (call.arguments as? [String: Any])?["roomId"] as? String,
             let uuid = self.callUUIDById.removeValue(forKey: roomId) {
            self.callProvider?.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded)
            self.callPayloadByUUID.removeValue(forKey: uuid)
          }
          result(true)
        } else if ["startGroupForeground", "registerVerifiedInvitation",
                   "consumeInvitation"].contains(call.method) {
          if call.method == "startGroupForeground",
             let roomId = (call.arguments as? [String: Any])?["roomId"] as? String,
             let uuid = self.callUUIDById[roomId] {
            self.callProvider?.reportCall(with: uuid, connectedAt: Date())
          }
          result(true)
        } else {
          result(FlutterMethodNotImplemented)
        }
      }

      let voip = FlutterMethodChannel(
        name: "ecc.stellar.app/ios_voip",
        binaryMessenger: controller.binaryMessenger
      )
      voipChannel = voip
      voip.setMethodCallHandler { [weak self] call, result in
        guard let self = self else {
          result(FlutterError(code: "UNAVAILABLE", message: "App delegate unavailable", details: nil))
          return
        }
        switch call.method {
        case "getVoipToken":
          if let token = self.voipToken {
            result(["token": token, "environment": self.voipEnvironment])
          } else {
            result(nil)
          }
        default:
          result(FlutterMethodNotImplemented)
        }
      }

      let share = FlutterMethodChannel(
        name: "ecc.stellar.app/share",
        binaryMessenger: controller.binaryMessenger
      )
      shareChannel = share
      share.setMethodCallHandler { [weak self] call, result in
        guard call.method == "takePendingSharedContent" else {
          result(FlutterMethodNotImplemented)
          return
        }
        result(self?.takePendingSharedContent() ?? [])
      }

      configureCallKit()
      registerForVoipPushes()

      let channel = FlutterMethodChannel(
        name: "ecc.stellar.app/wanted_mode_monitor",
        binaryMessenger: controller.binaryMessenger
      )
      wantedModeChannel = channel
      channel.setMethodCallHandler { [weak self] call, result in
        guard let self = self else {
          result(FlutterError(code: "UNAVAILABLE", message: "App delegate unavailable", details: nil))
          return
        }
        switch call.method {
        case "isDevicePasscodeAvailable":
          let context = LAContext()
          var error: NSError?
          result(context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error))
        case "setWipeEnabled":
          let arguments = call.arguments as? [String: Any]
          let enabled = arguments?["enabled"] as? Bool ?? false
          UserDefaults.standard.set(enabled, forKey: self.wantedModeEnabledKey)
          if !enabled {
            UserDefaults.standard.removeObject(forKey: self.wantedModePendingLockKey)
            self.stopProtectedDataMonitoring()
          }
          result(true)
        case "startMonitoring":
          guard UserDefaults.standard.bool(forKey: self.wantedModeEnabledKey) else {
            result(false)
            return
          }
          self.startProtectedDataMonitoring()
          result(true)
        case "stopMonitoring":
          self.stopProtectedDataMonitoring()
          result(true)
        case "getPendingLockChallenge":
          result(UserDefaults.standard.bool(forKey: self.wantedModePendingLockKey))
        case "revealPendingLockChallenge":
          let pending = UserDefaults.standard.bool(forKey: self.wantedModePendingLockKey)
          if pending { self.removePrivacyBlur() }
          result(pending)
        case "clearPendingLockChallenge":
          UserDefaults.standard.removeObject(forKey: self.wantedModePendingLockKey)
          self.removePrivacyBlur()
          result(true)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
      if UserDefaults.standard.bool(forKey: wantedModeEnabledKey) {
        startProtectedDataMonitoring()
      }
      if UserDefaults.standard.bool(forKey: wantedModePendingLockKey) {
        addPrivacyBlur()
      }
    }
    return launched
  }

  private var voipEnvironment: String {
    #if DEBUG
    return "development"
    #else
    return "production"
    #endif
  }

  private func configureCallKit() {
    let configuration = CXProviderConfiguration(localizedName: "Stellar ECC")
    configuration.supportsVideo = true
    configuration.maximumCallGroups = 1
    configuration.maximumCallsPerCallGroup = 1
    configuration.supportedHandleTypes = [.generic]
    let provider = CXProvider(configuration: configuration)
    provider.setDelegate(self, queue: .main)
    callProvider = provider
  }

  private func registerForVoipPushes() {
    let registry = PKPushRegistry(queue: .main)
    registry.delegate = self
    registry.desiredPushTypes = [.voIP]
    pushRegistry = registry
  }

  private func handleCallPlatformMethod(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    switch call.method {
    case "setCallActionHandlerReady":
      callActionHandlerReady = true
      result(pendingCallActions.isEmpty ? nil : pendingCallActions.removeFirst())
    case "startOutgoingCallForeground":
      guard let args = call.arguments as? [String: Any],
            let callId = args["callId"] as? String,
            let remoteNickname = args["remoteNickname"] as? String,
            let provider = callProvider else {
        result(false)
        return
      }
      let uuid = callUUIDById[callId] ?? UUID()
      callUUIDById[callId] = uuid
      let update = CXCallUpdate()
      update.remoteHandle = CXHandle(type: .generic, value: remoteNickname)
      update.hasVideo = (args["kind"] as? String) == "video"
      provider.reportOutgoingCall(with: uuid, startedConnectingAt: Date())
      provider.reportCall(with: uuid, updated: update)
      result(true)
    case "stopOutgoingCallForeground":
      result(true)
    case "setCallActive":
      guard let callId = (call.arguments as? [String: Any])?["callId"] as? String,
            let uuid = callUUIDById[callId],
            let provider = callProvider else {
        result(false)
        return
      }
      provider.reportCall(with: uuid, connectedAt: Date())
      result(true)
    case "setCallEnded":
      guard let callId = (call.arguments as? [String: Any])?["callId"] as? String,
            let uuid = callUUIDById.removeValue(forKey: callId),
            let provider = callProvider else {
        result(false)
        return
      }
      provider.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded)
      callPayloadByUUID.removeValue(forKey: uuid)
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func reportVoipIncomingCall(_ payload: [String: Any]) {
    let isGroupCall = (payload["type"] as? String) == "group-call"
    let callId = (isGroupCall ? payload["roomId"] : payload["callId"]) as? String
    let remoteNickname = payload["remoteNickname"] as? String ??
      (isGroupCall ? "Stellar group call" : "")
    guard let callId = callId, !callId.isEmpty,
          !remoteNickname.isEmpty,
          let provider = callProvider else { return }
    if isGroupCall && !NSPredicate(format: "SELF MATCHES %@", "^[a-f0-9]{32}$")
      .evaluate(with: callId.lowercased()) {
      return
    }
    if !isGroupCall &&
       (payload["kind"] as? String != "voice" && payload["kind"] as? String != "video") {
      return
    }

    if let existingUUID = callUUIDById[callId],
       callPayloadByUUID[existingUUID] != nil {
      return
    }
    let uuid = callUUIDById[callId] ?? UUID()
    callUUIDById[callId] = uuid
    callPayloadByUUID[uuid] = payload
    let update = CXCallUpdate()
    update.remoteHandle = CXHandle(type: .generic, value: remoteNickname)
    update.hasVideo = (payload["kind"] as? String) == "video"
    update.supportsHolding = false
    update.supportsGrouping = false
    update.supportsUngrouping = false
    provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
      if error != nil {
        self?.callUUIDById.removeValue(forKey: callId)
        self?.callPayloadByUUID.removeValue(forKey: uuid)
      }
    }
  }

  private func deliverCallAction(_ action: String, payload: [String: Any]) {
    var actionPayload = payload
    actionPayload["action"] = action
    if callActionHandlerReady, let channel = callChannel {
      channel.invokeMethod("incomingCallAction", arguments: actionPayload)
    } else {
      pendingCallActions.append(actionPayload)
    }
  }

  private func deliverGroupCallAction(_ action: String, roomId: String) {
    pendingGroupActions.append(["action": action, "roomId": roomId])
    groupCallsChannel?.invokeMethod("groupActionsAvailable", arguments: nil)
  }

  private func takePendingSharedContent() -> [[String: Any]] {
    guard let container = FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: "group.ecc.stellar.app"
    ) else { return [] }
    let manifestURL = container.appendingPathComponent("PendingShares/manifest.json")
    guard let data = try? Data(contentsOf: manifestURL),
          let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
      return []
    }
    try? FileManager.default.removeItem(at: manifestURL)
    return items.filter { item in
      guard let path = item["path"] as? String else {
        return item["text"] is String
      }
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            let size = attributes[.size] as? NSNumber else { return false }
      return size.intValue > 0 && size.intValue <= 8 * 1024 * 1024
    }
  }

  private func startProtectedDataMonitoring() {
    guard protectedDataObservers.isEmpty else { return }
    let center = NotificationCenter.default
    let willLock = center.addObserver(
      forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self = self,
            UserDefaults.standard.bool(forKey: self.wantedModeEnabledKey) else { return }
      UserDefaults.standard.set(true, forKey: self.wantedModePendingLockKey)
    }
    protectedDataObservers.append(willLock)
  }

  private func stopProtectedDataMonitoring() {
    for observer in protectedDataObservers {
      NotificationCenter.default.removeObserver(observer)
    }
    protectedDataObservers.removeAll()
  }

  // iOS has no screenshot-PREVENTION API (see Phase 8 platform-limitation
  // note) — the closest available mitigation is blurring content the
  // instant the app is about to be backgrounded, so it isn't visible in
  // the app-switcher snapshot. Actual screenshot events are detected and
  // disclosed to the chat participant from the Dart layer via
  // UIApplication.userDidTakeScreenshotNotification (ScreenshotObserver).
  override func applicationWillResignActive(_ application: UIApplication) {
    super.applicationWillResignActive(application)
    addPrivacyBlur()
  }

  override func applicationDidBecomeActive(_ application: UIApplication) {
    super.applicationDidBecomeActive(application)
    shareChannel?.invokeMethod("sharedContentAvailable", arguments: nil)
    if UserDefaults.standard.bool(forKey: wantedModePendingLockKey) {
      addPrivacyBlur()
      return
    }
    removePrivacyBlur()
  }

  private func addPrivacyBlur() {
    guard privacyBlurView == nil, let window = self.window else { return }
    let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterialDark))
    blur.frame = window.bounds
    blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    blur.tag = 999
    window.addSubview(blur)
    privacyBlurView = blur
  }

  private func removePrivacyBlur() {
    privacyBlurView?.removeFromSuperview()
    privacyBlurView = nil
  }
}

extension AppDelegate: PKPushRegistryDelegate {
  func pushRegistry(
    _ registry: PKPushRegistry,
    didUpdate pushCredentials: PKPushCredentials,
    for type: PKPushType
  ) {
    guard type == .voIP else { return }
    voipToken = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
    voipChannel?.invokeMethod("voipTokenUpdated", arguments: nil)
  }

  func pushRegistry(
    _ registry: PKPushRegistry,
    didInvalidatePushTokenFor type: PKPushType
  ) {
    guard type == .voIP else { return }
    voipToken = nil
    voipChannel?.invokeMethod("voipTokenUpdated", arguments: nil)
  }

  func pushRegistry(
    _ registry: PKPushRegistry,
    didReceiveIncomingPushWith payload: PKPushPayload,
    for type: PKPushType,
    completion: @escaping () -> Void
  ) {
    guard type == .voIP else {
      completion()
      return
    }
    let data = payload.dictionaryPayload
    reportVoipIncomingCall(data)
    completion()
  }
}

extension AppDelegate: CXProviderDelegate {
  func providerDidReset(_ provider: CXProvider) {
    callUUIDById.removeAll()
    callPayloadByUUID.removeAll()
    pendingCallActions.removeAll()
    pendingGroupActions.removeAll()
  }

  func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
    guard let payload = callPayloadByUUID[action.callUUID] else {
      action.fail()
      return
    }
    if (payload["type"] as? String) == "group-call" {
      if let roomId = payload["roomId"] as? String {
        deliverGroupCallAction("join", roomId: roomId)
      }
    } else {
      deliverCallAction("answer", payload: payload)
    }
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
    guard let payload = callPayloadByUUID.removeValue(forKey: action.callUUID) else {
      action.fulfill()
      return
    }
    if (payload["type"] as? String) == "group-call",
       let roomId = payload["roomId"] as? String {
      callUUIDById.removeValue(forKey: roomId)
      deliverGroupCallAction("decline", roomId: roomId)
    } else if let callId = payload["callId"] as? String {
      callUUIDById.removeValue(forKey: callId)
      deliverCallAction("reject", payload: payload)
    }
    action.fulfill()
  }

  func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {}
  func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {}
}

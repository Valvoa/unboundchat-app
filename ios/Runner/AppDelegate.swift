// SPDX-License-Identifier: MIT
import Flutter
import UIKit
import AVFoundation
import BackgroundTasks
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let scheduleIdentifier = AgentScheduleMethods.taskIdentifier
  private let scheduleMethods = AgentScheduleMethods()
  private let scheduleChannelName = "com.marko.unboundchat/agent_schedule"
  private var scheduleChannel: FlutterMethodChannel?
  private var backgroundScheduleEngine: FlutterEngine?
  private var backgroundScheduleLifetime: AgentScheduleTaskLifetime?
  private var privacyChannel: FlutterMethodChannel?
  private var scannerChannel: FlutterMethodChannel?
  private var screenAwakeChannel: FlutterMethodChannel?
  private var recoveryClipboard: RecoveryClipboardChannel?
  private var clipboardInstallation = NSObject()
  let hermesApns = HermesApnsBridge()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    BGTaskScheduler.shared.register(forTaskWithIdentifier: scheduleIdentifier, using: DispatchQueue.main) { task in
      guard let processing = task as? BGProcessingTask else {
        task.setTaskCompleted(success: false)
        return
      }
      self.runScheduleTask(processing)
    }
    let launched = super.application(application, didFinishLaunchingWithOptions: launchOptions)
    UNUserNotificationCenter.current().delegate = self
    hermesApns.registerIfConfigured()
    return launched
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    let clipboardMessenger = engineBridge.applicationRegistrar.messenger()
    let installation = NSObject()
    clipboardInstallation = installation
    if let previous = recoveryClipboard, previous.isAwaitingPrior {
      // Keep one bounded refusing barrier and its exact original join across
      // any further engine replacement. Do not create a new clean owner.
      previous.detachChannel()
      previous.attach(clipboardMessenger)
    } else {
      let previous = recoveryClipboard
      // Detach the old registration first, even when this is the same messenger.
      previous?.beginClosing()
      let clipboard = RecoveryClipboardChannel(prior: previous)
      clipboard.attach(clipboardMessenger)
      recoveryClipboard = clipboard
      previous?.close { [weak self] joined in
        // Supersession cannot discard the original physical join/debt.
        clipboard.finishPrior(clean: joined)
        guard let self, self.clipboardInstallation === installation,
          self.recoveryClipboard === clipboard else { return }
        if !joined { NSLog("Recovery clipboard retained unknown native publication") }
      }
    }
    // A new engine always has a typed refusing/ready channel before registration
    // or a delayed prior join can allow a MissingPlugin manual-copy fallback.
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    hermesApns.attach(engineBridge.applicationRegistrar.messenger())
    // A replacement engine has no live add-device page lease yet.
    screenAwakeChannel?.setMethodCallHandler(nil)
    UIApplication.shared.isIdleTimerDisabled = false
    let screenAwake = FlutterMethodChannel(
      name: "com.marko.unboundchat/screen_awake",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    screenAwakeChannel = screenAwake
    screenAwake.setMethodCallHandler { call, result in
      guard call.method == "setEnabled" else { result(FlutterMethodNotImplemented); return }
      guard let enabled = call.arguments as? Bool else {
        result(FlutterError(code: "invalid_shape", message: nil, details: nil))
        return
      }
      UIApplication.shared.isIdleTimerDisabled = enabled
      result(nil)
    }
    let scanner = FlutterMethodChannel(
      name: "com.marko.unboundchat/device_scanner",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    scannerChannel = scanner
    scanner.setMethodCallHandler { call, result in
      switch call.method {
      case "permanentlyDenied":
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        result(status == .denied || status == .restricted)
      case "openSettings":
        guard let url = URL(string: UIApplication.openSettingsURLString) else {
          result(FlutterError(code: "settings_unavailable", message: nil, details: nil))
          return
        }
        UIApplication.shared.open(url) { opened in
          if opened { result(nil) }
          else { result(FlutterError(code: "settings_unavailable", message: nil, details: nil)) }
        }
      default: result(FlutterMethodNotImplemented)
      }
    }
    let privacy = FlutterMethodChannel(
      name: SceneDelegate.privacyChannelName,
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    privacyChannel = privacy
    privacy.setMethodCallHandler { call, result in
      guard call.method == "ready" else { result(FlutterMethodNotImplemented); return }
      for scene in UIApplication.shared.connectedScenes {
        (scene.delegate as? SceneDelegate)?.requestPrivacyFrame()
      }
      result(nil)
    }
    let channel = FlutterMethodChannel(
      name: scheduleChannelName,
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    scheduleChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(FlutterError(code: "unavailable", message: nil, details: nil)); return }
      self.scheduleMethods.handle(call, result: result)
    }
  }

  override func applicationDidBecomeActive(_ application: UIApplication) {
    super.applicationDidBecomeActive(application)
    hermesApns.refreshAuthorization()
  }

  override func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
    hermesApns.didRegister(deviceToken)
  }

  override func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
    hermesApns.didFail()
  }

  override func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                            fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
    if !Self.captureHermesWake(userInfo, using: hermesApns, completion: completionHandler) {
      super.application(application, didReceiveRemoteNotification: userInfo, fetchCompletionHandler: completionHandler)
    }
  }

  override func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                      withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    let payload = notification.request.content.userInfo
    if !Self.captureHermesPresentation(payload, using: hermesApns, completion: completionHandler) {
      super.userNotificationCenter(center, willPresent: notification, withCompletionHandler: completionHandler)
    }
  }

  override func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                      withCompletionHandler completionHandler: @escaping () -> Void) {
    let payload = response.notification.request.content.userInfo
    if !Self.captureHermesTap(payload, using: hermesApns, completion: completionHandler) {
      super.userNotificationCenter(center, didReceive: response, withCompletionHandler: completionHandler)
    }
  }

  // Only a declined payload falls through to Flutter. For a claimed payload,
  // the bridge owns validation and the notification completion.
  static func captureHermesWake(_ payload: [AnyHashable: Any], using bridge: HermesApnsBridge,
                                completion: @escaping (UIBackgroundFetchResult) -> Void) -> Bool {
    guard HermesApnsSignalStore.handlesPayload(payload) else { return false }
    bridge.capture(payload, tap: false) { completion($0 ? .newData : .failed) }
    return true
  }

  static func captureHermesPresentation(_ payload: [AnyHashable: Any], using bridge: HermesApnsBridge,
                                        completion: @escaping (UNNotificationPresentationOptions) -> Void) -> Bool {
    guard HermesApnsSignalStore.handlesPayload(payload) else { return false }
    bridge.capture(payload, tap: false) { _ in completion([]) }
    return true
  }

  static func captureHermesTap(_ payload: [AnyHashable: Any], using bridge: HermesApnsBridge,
                               completion: @escaping () -> Void) -> Bool {
    guard HermesApnsSignalStore.handlesPayload(payload) else { return false }
    bridge.capture(payload, tap: true) { _ in completion() }
    return true
  }

  private func runScheduleTask(_ task: BGProcessingTask) {
    precondition(Thread.isMainThread)
    backgroundScheduleLifetime?.expire()
    let engine = FlutterEngine(name: "agent_schedule", project: nil,
                               allowHeadlessExecution: true)
    backgroundScheduleEngine = engine
    let channel = FlutterMethodChannel(name: scheduleChannelName,
                                       binaryMessenger: engine.binaryMessenger)
    let lifetime = AgentScheduleTaskLifetime(
      onMain: { action in
        if Thread.isMainThread { action() } else { DispatchQueue.main.async(execute: action) }
      },
      complete: { success in
        // Break the task -> expiration -> lifetime -> completion -> task cycle
        // after this owner's one settlement; late expiration cannot revive it.
        task.expirationHandler = nil
        task.setTaskCompleted(success: success)
      },
      destroy: { [weak self] in
        channel.setMethodCallHandler(nil)
        engine.destroyContext()
        if self?.backgroundScheduleEngine === engine {
          self?.backgroundScheduleEngine = nil
          self?.backgroundScheduleLifetime = nil
        }
      }
    )
    backgroundScheduleLifetime = lifetime
    task.expirationHandler = { lifetime.expire() }
    channel.setMethodCallHandler { [weak self] call, result in
      guard lifetime.isCurrent, let self else {
        result(FlutterError(code: "schedule_stopped", message: nil, details: nil))
        return
      }
      if call.method == "complete" {
        let args = call.arguments as? [String: Any]
        result(nil)
        lifetime.finish(args?["success"] as? Bool == true)
      } else {
        self.scheduleMethods.handle(call, isCurrent: { lifetime.isCurrent }, result: result)
      }
    }
    guard lifetime.isCurrent,
          engine.run(withEntrypoint: "agentScheduleHeadlessMain") else {
      lifetime.finish(false)
      return
    }
    GeneratedPluginRegistrant.register(with: engine)
  }
}

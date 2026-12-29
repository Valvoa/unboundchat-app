// SPDX-License-Identifier: MIT
import Flutter
import UIKit
import UserNotifications
import os.log

/// Foreground engine bridge. Scheduling/headless engines cannot acquire it.
final class HermesApnsBridge: NSObject, FlutterStreamHandler {
  static let channelName = "com.marko.unboundchat/hermes_apns"
  private static let maximumPendingServerAlerts = 64
  private let store: HermesApnsSignalStore
  private let context: () -> (environment: String, topic: String)?
  private let notifications: UNUserNotificationCenter
  private let register: () -> Void
  private var token: String?
  private var sink: FlutterEventSink?
  private var pendingServerAlerts: [[String: String]] = []
  private var methods: FlutterMethodChannel?
  private var events: FlutterEventChannel?
  private var installation = NSObject()
  private var streamRegistration: StreamRegistration?
  private var requestingAuthorization = false

  init(store: HermesApnsSignalStore = .applicationStore(),
       context: @escaping () -> (environment: String, topic: String)? = HermesApnsBridge.bundleContext,
       notifications: UNUserNotificationCenter = .current(),
       register: @escaping () -> Void = { UIApplication.shared.registerForRemoteNotifications() }) {
    self.store = store; self.context = context; self.notifications = notifications; self.register = register
    super.init()
  }

  static func bundleContext() -> (environment: String, topic: String)? {
    let bundle = Bundle.main
    guard let environment = bundle.object(forInfoDictionaryKey: "HermesApnsEnvironment") as? String,
      environment == "sandbox" || environment == "production",
      let topic = bundle.bundleIdentifier, topic == "com.marko.unboundchat" else { return nil }
    // This is declared context, not proof of the signed aps-environment. The
    // release preflight must qualify the actual signed artifact before enable.
    return (environment, topic)
  }

  func registerIfConfigured() {
    precondition(Thread.isMainThread)
    if context() != nil { register() } // Registration never asks permission.
  }

  func attach(_ messenger: FlutterBinaryMessenger) {
    precondition(Thread.isMainThread)
    // Unregister first even if Flutter supplies the same messenger again.
    // Original method results remain owned by their asynchronous callbacks.
    methods?.setMethodCallHandler(nil)
    events?.setStreamHandler(nil)
    sink = nil
    installation = NSObject()
    os_log("apns.engine.attached", log: .default, type: .info)
    let methodChannel = FlutterMethodChannel(name: Self.channelName + "/methods", binaryMessenger: messenger)
    let eventChannel = FlutterEventChannel(name: Self.channelName + "/events", binaryMessenger: messenger)
    methods = methodChannel; events = eventChannel
    methodChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(FlutterError(code: "apns_unavailable", message: nil, details: nil)); return }
      self.handle(call, result: result)
    }
    let registration = StreamRegistration(owner: self, installation: installation)
    streamRegistration = registration
    eventChannel.setStreamHandler(registration)
  }

  private final class StreamRegistration: NSObject, FlutterStreamHandler {
    weak var owner: HermesApnsBridge?
    let installation: NSObject
    init(owner: HermesApnsBridge, installation: NSObject) {
      self.owner = owner; self.installation = installation
      super.init()
    }
    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
      guard let owner, owner.installation === installation else { return nil }
      return owner.onListen(withArguments: arguments, eventSink: events)
    }
    func onCancel(withArguments arguments: Any?) -> FlutterError? {
      guard let owner, owner.installation === installation else { return nil }
      return owner.onCancel(withArguments: arguments)
    }
  }

  func didRegister(_ bytes: Data) {
    precondition(Thread.isMainThread)
    let value = bytes.map { String(format: "%02x", $0) }.joined()
    guard value.count >= 16, value.count <= 4096, value.count.isMultiple(of: 2), context() != nil else {
      didFail(); return
    }
    token = value
    readToken { [weak self] value in
      self?.publishToken(value)
    }
  }

  func refreshAuthorization() {
    precondition(Thread.isMainThread)
    readToken { [weak self] value in
      self?.publishToken(value)
    }
  }

  private func publishToken(_ value: [String: String]?) {
    if let value { sink?(["type": "token", "token": value] as [String: Any]) }
    else { sink?(["type": "unavailable"]) }
  }

  func didFail() {
    precondition(Thread.isMainThread)
    token = nil; sink?(["type": "unavailable"])
  }

  private func readToken(_ completion: @escaping ([String: String]?) -> Void) {
    notifications.getNotificationSettings { [weak self] settings in
      DispatchQueue.main.async {
        guard let self, settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional,
          let context = self.context(), let token = self.token else { completion(nil); return }
        completion(["provider": "apns", "value": token, "environment": context.environment, "topic": context.topic])
      }
    }
  }

  func capture(_ payload: [AnyHashable: Any], tap: Bool, completion: @escaping (Bool) -> Void) {
    if let alert = HermesApnsSignalStore.serverAlert(payload) {
      DispatchQueue.main.async {
        if let sink = self.sink {
          sink(alert)
        } else {
          // A launch notification can arrive before Dart subscribes.
          guard self.pendingServerAlerts.count < Self.maximumPendingServerAlerts else {
            os_log("apns.server_alert.buffer_full", log: .default, type: .error)
            completion(false)
            return
          }
          self.pendingServerAlerts.append(alert)
        }
        completion(true)
      }
      return
    }
    guard let signal = HermesApnsSignalStore.signal(payload, tap: tap) else { completion(false); return }
    store.capture(signal) { [weak self] result in
      switch result {
      case .success(let original): self?.sink?(["type": "signal", "signal": original] as [String: Any]); completion(true)
      case .failure: completion(false) // Joined original store failure, no fake ACK.
      }
    }
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "currentToken": readToken { result($0) }
    case "pendingSignals":
      store.pending { value in
        switch value {
        case .success(let records): result(records)
        case .failure: result(FlutterError(code: "apns_store_unavailable", message: nil, details: nil))
        }
      }
    case "acknowledge":
      guard let original = call.arguments as? [String: String] else {
        result(FlutterError(code: "invalid_apns_ack", message: nil, details: nil)); return
      }
      store.acknowledge(original) { value in
        switch value {
        case .success(let removed): result(removed)
        case .failure: result(FlutterError(code: "apns_store_unavailable", message: nil, details: nil))
        }
      }
    case "requestAuthorization":
      guard context() != nil else { result(false); return }
      guard UIApplication.shared.applicationState == .active, !requestingAuthorization else {
        result(FlutterError(code: "apns_authorization_unavailable", message: nil, details: nil)); return
      }
      requestingAuthorization = true
      notifications.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, error in
        DispatchQueue.main.async {
          guard let self else { result(false); return }
          self.requestingAuthorization = false
          if error != nil { result(FlutterError(code: "apns_authorization_unavailable", message: nil, details: nil)); return }
          if granted { self.registerIfConfigured() } else { self.didFail() }
          result(granted)
        }
      }
    default: result(FlutterMethodNotImplemented)
    }
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    let alerts = pendingServerAlerts
    pendingServerAlerts.removeAll()
    for alert in alerts { events(alert) }
    return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? { sink = nil; return nil }
}

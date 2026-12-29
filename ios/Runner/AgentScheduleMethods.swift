// SPDX-License-Identifier: MIT
import BackgroundTasks
import Foundation
import Flutter
import UserNotifications

/// The same scheduling protocol serves foreground and headless messengers.
final class AgentScheduleMethods {
  static let taskIdentifier = "com.marko.unboundchat.agentSchedule"
  static let notificationIdentifier = "agent_schedule_wake"

  private let cancelTask: (String) -> Void
  private let submitTask: (BGProcessingTaskRequest) throws -> Void
  private let addNotification: (UNNotificationRequest, @escaping (Error?) -> Void) -> Void
  private let removeNotifications: ([String]) -> Void
  private let timeZone: () -> String
  private let now: () -> Date
  private let onMain: (@escaping () -> Void) -> Void
  private var generation = 0
  private var pending: NotificationAction?
  private var inFlight: NotificationAction?

  private final class NotificationAction {
    let generation: Int
    let request: UNNotificationRequest?
    private var reply: FlutterResult?
    private let isCurrent: () -> Bool
    init(generation: Int, request: UNNotificationRequest?, isCurrent: @escaping () -> Bool,
         reply: @escaping FlutterResult) {
      self.generation = generation; self.request = request
      self.isCurrent = isCurrent; self.reply = reply
    }
    func finish(_ value: Any?) {
      let owned = reply
      reply = nil
      if isCurrent() { owned?(value) }
    }
  }

  init(
    cancelTask: @escaping (String) -> Void = {
      BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: $0)
    },
    submitTask: @escaping (BGProcessingTaskRequest) throws -> Void = {
      try BGTaskScheduler.shared.submit($0)
    },
    addNotification: @escaping (UNNotificationRequest, @escaping (Error?) -> Void) -> Void = { request, completion in
      UNUserNotificationCenter.current().add(request, withCompletionHandler: completion)
    },
    removeNotifications: @escaping ([String]) -> Void = {
      UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: $0)
    },
    timeZone: @escaping () -> String = { TimeZone.current.identifier },
    now: @escaping () -> Date = Date.init,
    onMain: @escaping (@escaping () -> Void) -> Void = { action in
      if Thread.isMainThread { action() } else { DispatchQueue.main.async(execute: action) }
    }
  ) {
    self.cancelTask = cancelTask
    self.submitTask = submitTask
    self.addNotification = addNotification
    self.removeNotifications = removeNotifications
    self.timeZone = timeZone
    self.now = now
    self.onMain = onMain
  }

  func handle(_ call: FlutterMethodCall, isCurrent: @escaping () -> Bool = { true },
              result: @escaping FlutterResult) {
    precondition(Thread.isMainThread)
    switch call.method {
    case "timeZone": result(timeZone())
    case "register": result(nil)
    case "unregister":
      cancelTask(Self.taskIdentifier)
      enqueue(nil, isCurrent: isCurrent, result: result)
    case "schedule":
      guard let args = call.arguments as? [String: Any],
        let dueMs = args["dueAtMs"] as? NSNumber,
        dueMs.doubleValue.isFinite,
        let title = args["title"] as? String,
        let body = args["body"] as? String
      else {
        result(FlutterError(code: "invalid_schedule", message: nil, details: nil))
        return
      }
      schedule(Date(timeIntervalSince1970: dueMs.doubleValue / 1000), title: title, body: body,
               isCurrent: isCurrent, result: result)
    default: result(FlutterMethodNotImplemented)
    }
  }

  private func schedule(_ due: Date, title: String, body: String,
                        isCurrent: @escaping () -> Bool, result: @escaping FlutterResult) {
    cancelTask(Self.taskIdentifier)
    let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
    request.requiresNetworkConnectivity = false
    request.requiresExternalPower = false
    request.earliestBeginDate = due
    do {
      try submitTask(request)
    } catch {
      // A local notification remains the wake path when iOS refuses BG time.
      NSLog("agent_schedule_background_submit_failed")
    }
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    let trigger = UNTimeIntervalNotificationTrigger(
      timeInterval: max(1, due.timeIntervalSince(now())), repeats: false
    )
    enqueue(UNNotificationRequest(
      identifier: Self.notificationIdentifier, content: content, trigger: trigger
    ), isCurrent: isCurrent, result: result)
  }

  // There is one unresolved native add and one coalesced latest desired action.
  // Replacing a pending action settles its caller without allocating a queue.
  private func enqueue(_ request: UNNotificationRequest?, isCurrent: @escaping () -> Bool,
                       result: @escaping FlutterResult) {
    generation += 1
    let superseded = FlutterError(code: "schedule_superseded", message: nil, details: nil)
    let oldPending = pending
    let oldFlight = inFlight
    pending = NotificationAction(generation: generation, request: request,
                                 isCurrent: isCurrent, reply: result)
    oldPending?.finish(superseded)
    oldFlight?.finish(superseded)
    drain()
  }

  private func drain() {
    precondition(Thread.isMainThread)
    guard inFlight == nil, let action = pending else { return }
    pending = nil
    // Every earlier add has actually completed before this removal is issued.
    removeNotifications([Self.notificationIdentifier])
    guard let request = action.request else { action.finish(nil); return }
    inFlight = action
    addNotification(request) { [self, action] error in
      onMain { [self, action] in
        guard inFlight === action else { return }
        inFlight = nil
        if action.generation != generation {
          removeNotifications([Self.notificationIdentifier])
          action.finish(FlutterError(code: "schedule_superseded", message: nil, details: nil))
        } else if error != nil {
          removeNotifications([Self.notificationIdentifier])
          action.finish(FlutterError(code: "schedule_notification_failed", message: nil, details: nil))
        } else {
          action.finish(nil)
        }
        drain()
      }
    }
  }

}

/// Cancellation is recorded before main-queue teardown, so late completion
/// cannot report success while expiration waits for the engine's main thread.
final class AgentScheduleTaskLifetime {
  private let lock = NSLock()
  private var cancelled = false
  private var finishQueued = false
  private var settled = false
  private let onMain: (@escaping () -> Void) -> Void
  private let complete: (Bool) -> Void
  private let destroy: () -> Void

  init(
    onMain: @escaping (@escaping () -> Void) -> Void,
    complete: @escaping (Bool) -> Void,
    destroy: @escaping () -> Void
  ) {
    self.onMain = onMain
    self.complete = complete
    self.destroy = destroy
  }

  var isCurrent: Bool {
    lock.lock()
    defer { lock.unlock() }
    return !cancelled && !finishQueued && !settled
  }

  func expire() {
    lock.lock()
    cancelled = true
    lock.unlock()
    finish(false)
  }

  func finish(_ success: Bool) {
    lock.lock()
    guard !finishQueued && !settled else { lock.unlock(); return }
    finishQueued = true
    lock.unlock()
    onMain { [self] in
      lock.lock()
      guard !settled else { lock.unlock(); return }
      settled = true
      let accepted = success && !cancelled
      lock.unlock()
      complete(accepted)
      destroy()
    }
  }
}

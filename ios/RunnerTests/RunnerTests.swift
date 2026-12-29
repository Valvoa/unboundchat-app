// SPDX-License-Identifier: MIT
import BackgroundTasks
import Flutter
import UIKit
import UserNotifications
import XCTest
@testable import Runner

class RunnerTests: XCTestCase {
  func testSharedForegroundAndHeadlessScheduleProtocolRearmsAndUnregistersOnlyOwnedWake() {
    let now = Date(timeIntervalSince1970: 1000)
    var tasks = [BGProcessingTaskRequest]()
    var cancels = [String]()
    var pending = [String: UNNotificationRequest]()
    let other = UNNotificationRequest(identifier: "other_family", content: UNMutableNotificationContent(), trigger: nil)
    pending[other.identifier] = other
    let methods = AgentScheduleMethods(
      cancelTask: { cancels.append($0) },
      submitTask: { tasks.append($0) },
      addNotification: { request, completion in pending[request.identifier] = request; completion(nil) },
      removeNotifications: { for identifier in $0 { pending.removeValue(forKey: identifier) } },
      timeZone: { "Europe/Zagreb" }, now: { now }
    )
    for due in [now.addingTimeInterval(60), now.addingTimeInterval(3660)] {
      var replied = false
      methods.handle(FlutterMethodCall(methodName: "schedule", arguments: [
        "dueAtMs": due.timeIntervalSince1970 * 1000,
        "title": "Synthetic wake", "body": "Synthetic fixture"
      ])) { result in XCTAssertNil(result); replied = true }
      XCTAssertTrue(replied)
      XCTAssertEqual(tasks.last?.identifier, AgentScheduleMethods.taskIdentifier)
      XCTAssertEqual(tasks.last?.earliestBeginDate, due)
      XCTAssertEqual(tasks.last?.requiresNetworkConnectivity, false)
      XCTAssertNotNil(pending[AgentScheduleMethods.notificationIdentifier])
    }
    methods.handle(FlutterMethodCall(methodName: "timeZone", arguments: nil)) {
      XCTAssertEqual($0 as? String, "Europe/Zagreb")
    }
    methods.handle(FlutterMethodCall(methodName: "register", arguments: nil)) { XCTAssertNil($0) }
    methods.handle(FlutterMethodCall(methodName: "unregister", arguments: nil)) { XCTAssertNil($0) }
    XCTAssertNil(pending[AgentScheduleMethods.notificationIdentifier])
    XCTAssertNotNil(pending[other.identifier])
    XCTAssertEqual(cancels, Array(repeating: AgentScheduleMethods.taskIdentifier, count: 3))
  }

  func testInvalidScheduleNeverPublishesARequest() {
    var calls = 0
    let methods = AgentScheduleMethods(
      cancelTask: { _ in calls += 1 }, submitTask: { _ in calls += 1 },
      addNotification: { _, _ in calls += 1 }, removeNotifications: { _ in calls += 1 }
    )
    let invalidArguments: [[String: Any]] = [
      [:], ["dueAtMs": Double.nan, "title": "Synthetic", "body": "Synthetic"]
    ]
    for arguments in invalidArguments {
      methods.handle(FlutterMethodCall(methodName: "schedule", arguments: arguments)) {
        XCTAssertTrue($0 is FlutterError)
      }
    }
    XCTAssertEqual(calls, 0)
  }

  func testUnregisterJoinsHeldAddThenRemovesWakeWithoutLateResurrection() {
    var completion: ((Error?) -> Void)?
    var pending = [String: UNNotificationRequest]()
    var cancels = 0
    var oldReplies = 0
    var unregisterReplies = 0
    let methods = AgentScheduleMethods(cancelTask: { _ in cancels += 1 }, submitTask: { _ in },
      addNotification: { request, done in pending[request.identifier] = request; completion = done },
      removeNotifications: { for id in $0 { pending.removeValue(forKey: id) } })
    methods.handle(FlutterMethodCall(methodName: "schedule", arguments: [
      "dueAtMs": 1000000, "title": "Synthetic", "body": "Fixture"
    ])) { result in XCTAssertTrue(result is FlutterError); oldReplies += 1 }
    XCTAssertEqual(oldReplies, 0)
    methods.handle(FlutterMethodCall(methodName: "unregister", arguments: nil)) {
      XCTAssertNil($0); unregisterReplies += 1
    }
    XCTAssertEqual(cancels, 2) // BG owner cancelled before the held add can settle.
    XCTAssertEqual(oldReplies, 1)
    XCTAssertEqual(unregisterReplies, 0)
    XCTAssertNotNil(pending[AgentScheduleMethods.notificationIdentifier])
    completion?(nil)
    XCTAssertNil(pending[AgentScheduleMethods.notificationIdentifier])
    XCTAssertEqual(unregisterReplies, 1)
    XCTAssertEqual(oldReplies, 1)
  }

  func testHeldAddCoalescesLatestReplacementAndFencesRetiredHeadlessReply() {
    var completions = [(Error?) -> Void]()
    var requests = [UNNotificationRequest]()
    var live = true
    var retiredReplies = 0
    var middleReplies = 0
    var finalReplies = 0
    let methods = AgentScheduleMethods(cancelTask: { _ in }, submitTask: { _ in },
      addNotification: { request, done in requests.append(request); completions.append(done) },
      removeNotifications: { _ in })
    func schedule(_ title: String, current: @escaping () -> Bool = { true }, reply: @escaping FlutterResult) {
      methods.handle(FlutterMethodCall(methodName: "schedule", arguments: [
        "dueAtMs": 1000000, "title": title, "body": "Fixture"
      ]), isCurrent: current, result: reply)
    }
    schedule("first", current: { live }) { _ in retiredReplies += 1 }
    live = false
    schedule("middle") { result in XCTAssertTrue(result is FlutterError); middleReplies += 1 }
    schedule("latest") { result in XCTAssertNil(result); finalReplies += 1 }
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(middleReplies, 1)
    XCTAssertEqual(finalReplies, 0)
    completions.removeFirst()(nil)
    XCTAssertEqual(requests.map { $0.content.title }, ["first", "latest"])
    XCTAssertEqual(retiredReplies, 0)
    completions.removeFirst()(nil)
    XCTAssertEqual(finalReplies, 1)
    XCTAssertEqual(middleReplies, 1)
  }

  func testFailedNativeAddReturnsOneCategoricalFailureAfterActualCompletion() {
    var completion: ((Error?) -> Void)?
    var replies = 0
    var removed = 0
    let methods = AgentScheduleMethods(cancelTask: { _ in }, submitTask: { _ in },
      addNotification: { _, done in completion = done }, removeNotifications: { _ in removed += 1 })
    methods.handle(FlutterMethodCall(methodName: "schedule", arguments: [
      "dueAtMs": 1000000, "title": "Synthetic", "body": "Fixture"
    ])) { result in
      XCTAssertEqual((result as? FlutterError)?.code, "schedule_notification_failed")
      replies += 1
    }
    XCTAssertEqual(replies, 0)
    completion?(NSError(domain: "synthetic", code: 1))
    XCTAssertEqual(replies, 1)
    XCTAssertEqual(removed, 2)
  }

  func testExpirationBeforeQueuedCompletionDestroysExactlyOnceAndForbidsLateSuccess() {
    var queued = [() -> Void]()
    var results = [Bool]()
    var destroys = 0
    let lifetime = AgentScheduleTaskLifetime(
      onMain: { queued.append($0) }, complete: { results.append($0) }, destroy: { destroys += 1 }
    )
    lifetime.finish(true)
    lifetime.expire()
    lifetime.finish(true)
    XCTAssertFalse(lifetime.isCurrent)
    XCTAssertEqual(queued.count, 1)
    queued.removeFirst()()
    lifetime.expire()
    XCTAssertEqual(results, [false])
    XCTAssertEqual(destroys, 1)
    XCTAssertTrue(queued.isEmpty)
  }

  func testCompletedTaskOwnsOneTeardown() {
    var results = [Bool]()
    var destroys = 0
    let lifetime = AgentScheduleTaskLifetime(
      onMain: { $0() }, complete: { results.append($0) }, destroy: { destroys += 1 }
    )
    lifetime.finish(true)
    lifetime.finish(false)
    lifetime.expire()
    XCTAssertEqual(results, [true])
    XCTAssertEqual(destroys, 1)
  }

  func testSceneCoverRemainsOpaqueUntilExactCurrentActivationAcknowledgement() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
    let privacy = ScenePrivacyCover(sceneIdentifier: "scene-a") { window }
    privacy.deactivate()
    XCTAssertTrue(privacy.isCovered)
    XCTAssertFalse(window.isHidden)
    XCTAssertTrue(window.isOpaque)
    XCTAssertEqual(window.backgroundColor, UIColor.black)
    XCTAssertNil(privacy.challenge)
    privacy.activate()
    let first = privacy.challenge!
    XCTAssertFalse(privacy.acknowledge(["sceneId": "scene-b", "nonce": first["nonce"]!]))
    privacy.deactivate()
    privacy.activate()
    XCTAssertFalse(privacy.acknowledge(first))
    XCTAssertTrue(privacy.isCovered)
    XCTAssertTrue(privacy.acknowledge(privacy.challenge))
    XCTAssertTrue(window.isHidden)
    XCTAssertFalse(privacy.isCovered)
  }

  func testSceneAcknowledgementsCannotUncoverSiblingOrBackgroundedScene() {
    let a = ScenePrivacyCover(sceneIdentifier: "a") { UIWindow(frame: .zero) }
    let b = ScenePrivacyCover(sceneIdentifier: "b") { UIWindow(frame: .zero) }
    a.activate(); b.activate()
    XCTAssertFalse(b.acknowledge(a.challenge))
    XCTAssertTrue(b.isCovered)
    let old = a.challenge
    a.deactivate()
    XCTAssertFalse(a.acknowledge(old))
    XCTAssertTrue(a.isCovered)
    XCTAssertTrue(b.acknowledge(b.challenge))
    XCTAssertTrue(a.isCovered)
  }
}

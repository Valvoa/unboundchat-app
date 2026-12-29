// SPDX-License-Identifier: MIT
import Foundation
import Darwin
import Flutter
import XCTest
@testable import Runner

final class HermesApnsBridgeTests: XCTestCase {
  private func root() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: directory) }
    return directory
  }
  private func payload(_ event: String = "event") -> [AnyHashable: Any] {
    ["event_type": "unbound_relay_event", "gateway_id": "gateway", "channel_id": "channel",
     "event_id": event, "cursor": "42", "aps": ["alert": "Synthetic generic alert"]]
  }
  private func capture(_ store: HermesApnsSignalStore, _ signal: [String: String]) throws -> [String: String] {
    let done = expectation(description: "Actual durable publication")
    var outcome: Result<[String: String], Error>?
    store.capture(signal) { outcome = $0; done.fulfill() }
    wait(for: [done], timeout: 2)
    return try XCTUnwrap(outcome).get()
  }
  private func pending(_ store: HermesApnsSignalStore) throws -> [[String: String]] {
    let done = expectation(description: "Actual native read")
    var outcome: Result<[[String: String]], Error>?
    store.pending { outcome = $0; done.fulfill() }
    wait(for: [done], timeout: 2)
    return try XCTUnwrap(outcome).get()
  }
  private func ack(_ store: HermesApnsSignalStore, _ record: [String: String]) throws -> Bool {
    let done = expectation(description: "Actual native ACK write")
    var outcome: Result<Bool, Error>?
    store.acknowledge(record) { outcome = $0; done.fulfill() }
    wait(for: [done], timeout: 2)
    return try XCTUnwrap(outcome).get()
  }

  private func e2ePayload(_ cursor: Int = 42) -> [AnyHashable: Any] {
    ["v": 1, "binding": "gw-test", "device": String(repeating: "ab", count: 16),
     "epoch": 3, "cursor": cursor, "aps": ["alert": "Synthetic generic alert"]]
  }

  @MainActor
  func testAppDelegateCapturesE2eAndLegacyWakesPresentationsAndTaps() throws {
    let payloads = [
      [e2ePayload(42), e2ePayload(43), e2ePayload(44)],
      [payload("wake"), payload("foreground"), payload("tap")],
    ]
    for (index, notifications) in payloads.enumerated() {
      let store = HermesApnsSignalStore(directory: try root())
      let bridge = HermesApnsBridge(store: store, context: { nil }, register: {})
      let wake = expectation(description: "Background wake captured")
      let presentation = expectation(description: "Foreground notification captured")
      let tap = expectation(description: "Notification tap captured")
      XCTAssertTrue(notifications.allSatisfy(HermesApnsSignalStore.handlesPayload))
      XCTAssertTrue(AppDelegate.captureHermesWake(notifications[0], using: bridge) { result in
        XCTAssertEqual(result, .newData)
        wake.fulfill()
      })
      XCTAssertTrue(AppDelegate.captureHermesPresentation(notifications[1], using: bridge) { options in
        XCTAssertEqual(options, [])
        presentation.fulfill()
      })
      XCTAssertTrue(AppDelegate.captureHermesTap(notifications[2], using: bridge) { tap.fulfill() })
      wait(for: [wake, presentation, tap], timeout: 2)

      let signals = try pending(store)
      XCTAssertEqual(signals.map { $0["type"] }, ["wake", "wake", "tap"])
      if index == 0 {
        XCTAssertEqual(signals.map { $0["cursor"] }, ["42", "43", "44"])
        XCTAssertEqual(signals.map { $0["transport"] }, ["e2e_v1", "e2e_v1", "e2e_v1"])
      } else {
        XCTAssertEqual(signals.map { $0["event_id"] }, ["wake", "foreground", "tap"])
        XCTAssertTrue(signals.allSatisfy { $0["transport"] == nil })
      }
    }
  }

  @MainActor
  func testAppDelegateForwardsServerAlertsThroughTheEventStream() throws {
    let store = HermesApnsSignalStore(directory: try root())
    let bridge = HermesApnsBridge(store: store, context: { nil }, register: {})
    let events = ["server_offline", "server_recovered", "server_outage_summary"]
    let notifications: [[AnyHashable: Any]] = events.enumerated().map { index, event in
      ["binding": "gw-test", "event": event, "time": 100 + index,
       "aps": ["alert": ["title": "Synthetic provider title"], "content-available": 1] as [String: Any]]
    }

    // The wake can arrive before Dart subscribes, including during app launch.
    let wake = expectation(description: "Server alert wake completed")
    XCTAssertTrue(AppDelegate.captureHermesWake(notifications[0], using: bridge) { result in
      XCTAssertEqual(result, .newData)
      wake.fulfill()
    })
    wait(for: [wake], timeout: 2)

    var received = [[String: String]]()
    XCTAssertNil(bridge.onListen(withArguments: nil) { value in
      guard let alert = value as? [String: String] else {
        XCTFail("Expected a flat server alert")
        return
      }
      received.append(alert)
    })
    let presentation = expectation(description: "Server alert presentation completed")
    XCTAssertTrue(AppDelegate.captureHermesPresentation(notifications[1], using: bridge) { options in
      XCTAssertEqual(options, [])
      presentation.fulfill()
    })
    let tap = expectation(description: "Server alert tap completed")
    XCTAssertTrue(AppDelegate.captureHermesTap(notifications[2], using: bridge) { tap.fulfill() })
    wait(for: [presentation, tap], timeout: 2)

    XCTAssertEqual(received, events.enumerated().map { index, event in
      ["binding": "gw-test", "event": event, "time": String(100 + index)]
    })
    XCTAssertEqual(try pending(store), [])
  }

  @MainActor
  func testAppDelegateLeavesUnrelatedNotificationsToFlutter() throws {
    let store = HermesApnsSignalStore(directory: try root())
    let bridge = HermesApnsBridge(store: store, context: { nil }, register: {})
    let unrelated: [[AnyHashable: Any]] = [
      ["foo": "bar"],
      ["binding": "gw-test", "event": "server_offline"],
      ["binding": "gw-test", "event": "unrelated", "time": 100],
      ["binding": "gw-test", "event": "server_offline", "time": true],
      ["binding": "gw-test", "event": "server_offline", "time": 100, "event_type": "another_event"],
    ]
    for notification in unrelated {
      XCTAssertFalse(HermesApnsSignalStore.handlesPayload(notification))
      XCTAssertFalse(AppDelegate.captureHermesWake(notification, using: bridge) { _ in
        XCTFail("Flutter owns the background completion")
      })
      XCTAssertFalse(AppDelegate.captureHermesPresentation(notification, using: bridge) { _ in
        XCTFail("Flutter owns the presentation completion")
      })
      XCTAssertFalse(AppDelegate.captureHermesTap(notification, using: bridge) {
        XCTFail("Flutter owns the tap completion")
      })
    }
    XCTAssertEqual(try pending(store), [])
  }

  @MainActor
  func testAppDelegateReportsMalformedE2eWakeAsFailed() throws {
    let store = HermesApnsSignalStore(directory: try root())
    let bridge = HermesApnsBridge(store: store, context: { nil }, register: {})
    var malformed = e2ePayload()
    malformed["epoch"] = 0
    malformed["event"] = "server_offline"
    malformed["time"] = 100
    let finished = expectation(description: "Malformed wake completed")
    XCTAssertTrue(HermesApnsSignalStore.handlesPayload(malformed))
    XCTAssertTrue(AppDelegate.captureHermesWake(malformed, using: bridge) { result in
      XCTAssertEqual(result, .failed)
      finished.fulfill()
    })
    wait(for: [finished], timeout: 2)
    XCTAssertEqual(try pending(store), [])
  }

  func testE2eProviderPayloadDispatchRestartTapReplacementAndExactACK() throws {
    let directory = try root()
    let store = HermesApnsSignalStore(directory: directory)
    let bridge = HermesApnsBridge(store: store, context: { nil }, register: {})
    let captured = expectation(description: "E2E background wake durably accepted")
    bridge.capture(e2ePayload(), tap: false) { accepted in
      XCTAssertTrue(accepted); captured.fulfill()
    }
    wait(for: [captured], timeout: 2)
    let wake = try XCTUnwrap(pending(HermesApnsSignalStore(directory: directory)).first)
    XCTAssertEqual(wake["transport"], "e2e_v1")
    XCTAssertEqual(wake["gateway_id"], "gw-test")
    XCTAssertEqual(wake["channel_id"], "e2e")
    XCTAssertEqual(wake["event_id"], "e2e:" + String(repeating: "ab", count: 16) + ":3:42")
    let tap = try capture(store, XCTUnwrap(HermesApnsSignalStore.signal(e2ePayload(), tap: true)))
    XCTAssertFalse(try ack(store, wake))
    XCTAssertNotEqual(tap["nonce"], wake["nonce"])
    XCTAssertEqual(try pending(HermesApnsSignalStore(directory: directory)), [tap])
    XCTAssertTrue(try ack(store, tap))
    XCTAssertEqual(try pending(store), [])
  }

  func testE2eOverflowAndMalformedHintsPreserveBoundedOpaqueJournal() throws {
    let directory = try root(); let store = HermesApnsSignalStore(directory: directory)
    for cursor in 0...65 {
      _ = try capture(store, XCTUnwrap(HermesApnsSignalStore.signal(e2ePayload(cursor), tap: false)))
    }
    let records = try pending(HermesApnsSignalStore(directory: directory))
    XCTAssertEqual(records.count, 64)
    XCTAssertEqual(records.filter { $0["type"] == "resync" }.count, 1)
    let bytes = try Data(contentsOf: directory.appendingPathComponent("signals.json"))
    XCTAssertLessThanOrEqual(bytes.count, 65536)
    XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("Synthetic generic alert"))
    for (field, value) in [("v", 2 as Any), ("v", true as Any), ("binding", "foreign" as Any),
                            ("device", "AB" as Any), ("epoch", 0 as Any), ("epoch", true as Any),
                            ("cursor", true as Any), ("cursor", 9007199254740992 as Any),
                            ("epoch", 1.5 as Any)] {
      var malformed = e2ePayload(); malformed[field] = value
      XCTAssertNil(HermesApnsSignalStore.signal(malformed, tap: false))
    }
    var disguised = payload(); disguised["channel_id"] = "e2e"
    XCTAssertNil(HermesApnsSignalStore.signal(disguised, tap: false))
    XCTAssertEqual(try pending(store), records)
  }

  func testRealWriteRestartBackupExclusionAndExactNonceACK() throws {
    let directory = try root()
    let store = HermesApnsSignalStore(directory: directory)
    let original = try capture(store, XCTUnwrap(HermesApnsSignalStore.signal(payload(), tap: false)))
    let restarted = HermesApnsSignalStore(directory: directory)
    XCTAssertEqual(try pending(restarted), [original])
    XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    let attributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("signals.json").path)
    XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
    var foreign = original; foreign["nonce"] = UUID().uuidString.lowercased()
    XCTAssertFalse(try ack(restarted, foreign))
    XCTAssertEqual(try pending(restarted), [original])
    XCTAssertTrue(try ack(restarted, original))
    XCTAssertEqual(try pending(HermesApnsSignalStore(directory: directory)), [])
  }

  func testDuplicateWakeAndTapReplacementConserveOriginalACKTuple() throws {
    let store = HermesApnsSignalStore(directory: try root())
    let wake = try capture(store, XCTUnwrap(HermesApnsSignalStore.signal(payload(), tap: false)))
    XCTAssertEqual(try capture(store, XCTUnwrap(HermesApnsSignalStore.signal(payload(), tap: false))), wake)
    let tap = try capture(store, XCTUnwrap(HermesApnsSignalStore.signal(payload(), tap: true)))
    XCTAssertNotEqual(tap["nonce"], wake["nonce"])
    XCTAssertFalse(try ack(store, wake))
    XCTAssertEqual(try capture(store, XCTUnwrap(HermesApnsSignalStore.signal(payload(), tap: false))), tap)
    XCTAssertEqual(try pending(store), [tap])
  }

  func testOverflowKeepsBoundedDurableResyncAndNoPresentationContent() throws {
    let directory = try root(); let store = HermesApnsSignalStore(directory: directory)
    for i in 0...65 {
      _ = try capture(store, XCTUnwrap(HermesApnsSignalStore.signal(payload("event-\(i)"), tap: false)))
    }
    let records = try pending(store)
    XCTAssertEqual(records.count, 64)
    XCTAssertEqual(records.filter { $0["type"] == "resync" }.count, 1)
    let data = try Data(contentsOf: directory.appendingPathComponent("signals.json"))
    XCTAssertLessThanOrEqual(data.count, 65536)
    XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("Synthetic generic alert"))
    XCTAssertEqual(try pending(HermesApnsSignalStore(directory: directory)), records)
  }

  func testUTF8ByteBudgetRetainsResyncInsteadOfFailingPredictableCapacity() throws {
    let directory = try root(); let store = HermesApnsSignalStore(directory: directory)
    for i in 0..<64 {
      var hint = payload(String(i) + String(repeating: "🌊", count: 190))
      hint["gateway_id"] = String(repeating: "🌊", count: 200)
      hint["channel_id"] = String(repeating: "🌊", count: 200)
      _ = try capture(store, XCTUnwrap(HermesApnsSignalStore.signal(hint, tap: false)))
    }
    let records = try pending(store)
    XCTAssertLessThanOrEqual(records.count, 64)
    XCTAssertEqual(records.filter { $0["type"] == "resync" }.count, 1)
    XCTAssertLessThanOrEqual(try Data(contentsOf: directory.appendingPathComponent("signals.json")).count, 65536)
    XCTAssertEqual(try pending(HermesApnsSignalStore(directory: directory)), records)
  }

  func testMalformedInterruptedCandidateRefusesWithoutDeletingCanonicalOrForeignFiles() throws {
    let directory = try root(); let store = HermesApnsSignalStore(directory: directory)
    _ = try capture(store, XCTUnwrap(HermesApnsSignalStore.signal(payload(), tap: false)))
    let canonical = directory.appendingPathComponent("signals.json")
    let before = try Data(contentsOf: canonical)
    let candidate = directory.appendingPathComponent("pending-\(UUID().uuidString).json")
    try Data("not JSON".utf8).write(to: candidate)
    XCTAssertThrowsError(try pending(HermesApnsSignalStore(directory: directory)))
    XCTAssertEqual(try Data(contentsOf: canonical), before)
    XCTAssertEqual(try Data(contentsOf: candidate), Data("not JSON".utf8))
  }

  func testMalformedHintsNeverWriteOrEchoProviderContent() throws {
    let directory = try root(); let store = HermesApnsSignalStore(directory: directory)
    var bad = payload(); bad["gateway_id"] = "foreign\nvalue"
    XCTAssertNil(HermesApnsSignalStore.signal(bad, tap: false))
    bad = payload(); bad["cursor"] = "9007199254740992"
    XCTAssertNil(HermesApnsSignalStore.signal(bad, tap: false))
    bad = payload(); bad["cursor"] = true
    XCTAssertNil(HermesApnsSignalStore.signal(bad, tap: false))
    bad = payload(); bad["event_id"] = String(repeating: "x", count: 201)
    XCTAssertNil(HermesApnsSignalStore.signal(bad, tap: true))
    XCTAssertEqual(try pending(store), [])
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("signals.json").path))
  }

  func testCompletionWaitsForActualPublicationAndOnlyRepliesOnce() throws {
    let directory = try root()
    let entered = expectation(description: "Original native write entered")
    let settled = expectation(description: "Original native write settled")
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    var count = 0
    let store = HermesApnsSignalStore(directory: directory, beforePublication: {
      entered.fulfill()
      guard release.wait(timeout: .now() + 2) == .success else { throw HermesApnsSignalStore.Failure.unavailable }
    })
    store.capture(try XCTUnwrap(HermesApnsSignalStore.signal(payload(), tap: false))) { result in
      if case .failure = result { XCTFail("Actual publication failed") }
      count += 1; settled.fulfill()
    }
    wait(for: [entered], timeout: 1)
    XCTAssertEqual(count, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("signals.json").path))
    release.signal()
    wait(for: [settled], timeout: 2)
    XCTAssertEqual(count, 1)
    XCTAssertEqual(try pending(HermesApnsSignalStore(directory: directory)).count, 1)
  }

  func testFailedPublicationRetainsPreimageAndRefusesFalseCleanACK() throws {
    let directory = try root()
    let original = try capture(HermesApnsSignalStore(directory: directory),
      XCTUnwrap(HermesApnsSignalStore.signal(payload(), tap: false)))
    let failed = HermesApnsSignalStore(directory: directory, beforePublication: { throw HermesApnsSignalStore.Failure.unavailable })
    XCTAssertThrowsError(try capture(failed, XCTUnwrap(HermesApnsSignalStore.signal(payload("replacement"), tap: false))))
    XCTAssertThrowsError(try ack(failed, original))
    let recovered = try pending(HermesApnsSignalStore(directory: directory))
    XCTAssertTrue(recovered.contains(original))
    XCTAssertTrue(recovered.contains { $0["event_id"] == "replacement" })
    XCTAssertEqual(recovered.filter { $0["type"] == "resync" }.count, 1)
    XCTAssertEqual(try pending(HermesApnsSignalStore(directory: directory)), recovered)
  }

  func testAdmissionIncludesMainCompletionAndOverflowHasNoNativeEffect() throws {
    let directory = try root()
    let entered = expectation(description: "Original publication held")
    let callbacks = expectation(description: "All original admitted callbacks joined")
    callbacks.expectedFulfillmentCount = HermesApnsSignalStore.maximumInFlightOperations
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    var publications = 0
    let store = HermesApnsSignalStore(directory: directory, beforePublication: {
      publications += 1
      if publications == 1 {
        entered.fulfill()
        guard release.wait(timeout: .now() + 2) == .success else {
          throw HermesApnsSignalStore.Failure.unavailable
        }
      }
    })
    var rejectedCallbacks = 0
    store.capture(try XCTUnwrap(HermesApnsSignalStore.signal(payload("original"), tap: false))) { result in
      if case .failure = result { XCTFail("Original durable capture failed") }
      // Even though native work is done, its completion still owns a slot.
      store.pending { nested in
        if case .success = nested { XCTFail("Completion reentry escaped the admission bound") }
        rejectedCallbacks += 1
      }
      callbacks.fulfill()
    }
    wait(for: [entered], timeout: 1)
    for _ in 1..<HermesApnsSignalStore.maximumInFlightOperations {
      store.pending { result in
        if case .failure = result { XCTFail("Original admitted read failed") }
        callbacks.fulfill()
      }
    }
    store.capture(try XCTUnwrap(HermesApnsSignalStore.signal(payload("refused"), tap: true))) { result in
      if case .success = result { XCTFail("Refused capture reported durable success") }
      rejectedCallbacks += 1
    }
    XCTAssertEqual(rejectedCallbacks, 1)
    XCTAssertEqual(publications, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("signals.json").path))
    release.signal()
    wait(for: [callbacks], timeout: 2)
    XCTAssertEqual(rejectedCallbacks, 2)
    let records = try pending(store)
    XCTAssertEqual(records.filter { $0["type"] == "resync" }.count, 1)
    XCTAssertTrue(records.contains { $0["event_id"] == "original" })
    XCTAssertFalse(records.contains { $0["event_id"] == "refused" })
    XCTAssertEqual(try pending(HermesApnsSignalStore(directory: directory)), records)
  }

  func testPublicationWaitsForActualOriginalDirectoryClose() throws {
    let directory = try root()
    let entered = expectation(description: "Original directory close entered")
    let finished = expectation(description: "Close and completion actually settled")
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    var callbacks = 0
    var closes = 0
    let store = HermesApnsSignalStore(directory: directory, closeDescriptor: { descriptor in
      entered.fulfill()
      guard release.wait(timeout: .now() + 2) == .success else {
        _ = Darwin.close(descriptor)
        errno = ETIMEDOUT
        return -1
      }
      closes += 1
      return Darwin.close(descriptor)
    })
    store.capture(try XCTUnwrap(HermesApnsSignalStore.signal(payload(), tap: false))) { result in
      if case .failure = result { XCTFail("Actual close failed") }
      callbacks += 1
      finished.fulfill()
    }
    wait(for: [entered], timeout: 1)
    XCTAssertEqual(callbacks, 0)
    XCTAssertEqual(closes, 0)
    release.signal()
    wait(for: [finished], timeout: 2)
    XCTAssertEqual(callbacks, 1)
    XCTAssertEqual(closes, 1)
    XCTAssertEqual(try pending(HermesApnsSignalStore(directory: directory)).count, 1)
  }

  func testUnknownDirectoryCloseRetainsFailureWithoutNumericDescriptorRetry() throws {
    for synchronizationFailed in [false, true] {
      let directory = try root()
      var closes = 0
      let store = HermesApnsSignalStore(directory: directory, synchronizeDescriptor: { descriptor in
        let actual = Darwin.fsync(descriptor)
        if actual != 0 { return actual }
        if synchronizationFailed { errno = EIO; return -1 }
        return 0
      }, closeDescriptor: { descriptor in
        closes += 1
        // Join the real FD, then simulate an uncertain reported outcome. A
        // production retry of this consumed numeric descriptor would be unsafe.
        XCTAssertEqual(Darwin.close(descriptor), 0)
        errno = EBADF
        return -1
      })
      var failure: HermesApnsSignalStore.DirectorySettlementFailure?
      XCTAssertThrowsError(try capture(store, XCTUnwrap(HermesApnsSignalStore.signal(payload(), tap: false)))) {
        failure = $0 as? HermesApnsSignalStore.DirectorySettlementFailure
      }
      XCTAssertEqual(try XCTUnwrap(failure).synchronizationErrno, synchronizationFailed ? EIO : nil)
      XCTAssertEqual(failure?.closeErrno, EBADF)
      XCTAssertThrowsError(try pending(store))
      XCTAssertEqual(closes, 1)
      XCTAssertEqual(try pending(HermesApnsSignalStore(directory: directory)).count, 1)
    }
  }

  func testUnconfiguredNativeBridgeNeverRegistersAndMalformedCaptureCompletesOnce() throws {
    var registrations = 0; var replies = 0
    let bridge = HermesApnsBridge(store: HermesApnsSignalStore(directory: try root()), context: { nil },
      register: { registrations += 1 })
    bridge.registerIfConfigured()
    XCTAssertEqual(registrations, 0)
    bridge.handle(FlutterMethodCall(methodName: "requestAuthorization", arguments: nil)) {
      XCTAssertEqual($0 as? Bool, false); replies += 1
    }
    bridge.capture(["type": "foreign"], tap: false) { XCTAssertFalse($0); replies += 1 }
    XCTAssertEqual(replies, 2)
    XCTAssertEqual(registrations, 0)
  }
}

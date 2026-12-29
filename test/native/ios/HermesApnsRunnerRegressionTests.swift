// SPDX-License-Identifier: MIT
import Foundation
import Flutter
import XCTest
@testable import Runner

// Compile in the RunnerTests target on an Apple host. Kept in test/ because
// this delegated lane may not edit the Xcode project or ios/RunnerTests.
final class HermesApnsRunnerRegressionTests: XCTestCase {
  private func root() throws -> URL {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("apns-regression-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return root
  }
  private func signal(_ id: Int, tap: Bool) -> [String: String] {
    HermesApnsSignalStore.signal(["event_type": "unbound_relay_event", "gateway_id": "gateway",
      "channel_id": "channel", "event_id": "event-\(id)", "cursor": String(id)], tap: tap)!
  }
  private func capture(_ store: HermesApnsSignalStore, _ signal: [String: String]) throws -> [String: String] {
    let done = expectation(description: "Capture physically settled")
    var value: Result<[String: String], Error>?
    store.capture(signal) { value = $0; done.fulfill() }
    wait(for: [done], timeout: 3)
    return try XCTUnwrap(value).get()
  }
  private func pending(_ store: HermesApnsSignalStore) throws -> [[String: String]] {
    let done = expectation(description: "Read physically settled")
    var value: Result<[[String: String]], Error>?
    store.pending { value = $0; done.fulfill() }
    wait(for: [done], timeout: 3)
    return try XCTUnwrap(value).get()
  }
  private func ack(_ store: HermesApnsSignalStore, _ original: [String: String]) throws -> Bool {
    let done = expectation(description: "Exact ACK physically settled")
    var value: Result<Bool, Error>?
    store.acknowledge(original) { value = $0; done.fulfill() }
    wait(for: [done], timeout: 3)
    return try XCTUnwrap(value).get()
  }

  func testTornOwnedCandidatesRetainCanonicalAndCompleteTapPrefixWithDurableDebt() throws {
    for fragment in [Data(), Data("[{".utf8)] {
      let directory = try root()
      let canonical = try capture(HermesApnsSignalStore(directory: directory), signal(1, tap: true))
      var tap = signal(2, tap: true); tap["nonce"] = UUID().uuidString.lowercased()
      var prefix = try JSONSerialization.data(withJSONObject: [tap], options: [.sortedKeys])
      prefix.removeLast(); prefix.append(contentsOf: ",{".utf8)
      for bytes in [fragment, prefix] {
        try bytes.write(to: directory.appendingPathComponent("pending-\(UUID().uuidString).json"))
      }
      var events: [(String, Int)] = []
      let store = HermesApnsSignalStore(directory: directory, diagnostic: { events.append(($0, $1)) })
      let records = try pending(store)
      XCTAssertTrue(records.contains(canonical)); XCTAssertTrue(records.contains(tap))
      let debt = try XCTUnwrap(records.first { $0["type"] == "resync" })
      XCTAssertTrue(events.contains { $0.0 == "apns.journal.degraded" && $0.1 == 2 })
      XCTAssertEqual(try pending(HermesApnsSignalStore(directory: directory)), records)
      var stale = tap; stale["nonce"] = UUID().uuidString.lowercased()
      XCTAssertFalse(try ack(store, stale))
      XCTAssertTrue(try ack(store, canonical)); XCTAssertTrue(try ack(store, tap))
      XCTAssertEqual(try pending(store), [debt])
      _ = try capture(store, signal(3, tap: false))
      XCTAssertTrue(try pending(store).contains(debt))
      XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path)
        .contains { $0.hasPrefix("pending-") })
    }
  }

  func testRecoveryPublicationFailureLeavesCandidatesAndReportsFailure() throws {
    let directory = try root()
    let canonical = try capture(HermesApnsSignalStore(directory: directory), signal(1, tap: true))
    let candidate = directory.appendingPathComponent("pending-\(UUID().uuidString).json")
    try Data().write(to: candidate)
    var events: [String] = []
    let store = HermesApnsSignalStore(directory: directory, diagnostic: { code, _ in events.append(code) },
      beforePublication: { throw HermesApnsSignalStore.Failure.unavailable })
    XCTAssertThrowsError(try pending(store))
    XCTAssertTrue(events.contains("apns_store_unavailable"))
    XCTAssertTrue(FileManager.default.fileExists(atPath: candidate.path))
    XCTAssertTrue(try pending(HermesApnsSignalStore(directory: directory)).contains(canonical))
  }

  func testOverflowRetainsNewestTapPrefersWakesAndBoundsAllTapJournal() throws {
    for allTaps in [false, true] {
      let directory = try root()
      var events: [String] = []
      let store = HermesApnsSignalStore(directory: directory, diagnostic: { code, _ in events.append(code) })
      var originals: [[String: String]] = []
      for id in 0..<64 { originals.append(try capture(store, signal(id, tap: allTaps || id == 0))) }
      let newest = try capture(store, signal(64, tap: true))
      XCTAssertEqual(newest["type"], "tap")
      let records = try pending(HermesApnsSignalStore(directory: directory))
      XCTAssertEqual(records.count, 64); XCTAssertTrue(records.contains(newest))
      XCTAssertEqual(records.filter { $0["type"] == "resync" }.count, 1)
      XCTAssertTrue(events.contains("apns.journal.overflow"))
      if allTaps { XCTAssertFalse(records.contains(originals[0])) }
      else { XCTAssertTrue(records.contains(originals[0])) }
      XCTAssertLessThanOrEqual(try Data(contentsOf: directory.appendingPathComponent("signals.json")).count, 65536)
      var forged = newest; forged["nonce"] = UUID().uuidString.lowercased()
      XCTAssertFalse(try ack(store, forged)); XCTAssertTrue(try ack(store, newest))
    }
  }

  func testReplacementMessengerPreservesOriginalRepliesAndFencesStaleStreams() throws {
    let bridge = HermesApnsBridge(store: HermesApnsSignalStore(directory: try root()), context: { nil }, register: {})
    let first = ApnsMessenger(); let second = ApnsMessenger()
    let methods = HermesApnsBridge.channelName + "/methods"
    let events = HermesApnsBridge.channelName + "/events"
    bridge.attach(first)
    let staleStream = try XCTUnwrap(first.handlers[events])
    let originalReply = expectation(description: "Original method result survives replacement")
    first.call(methods, "pendingSignals") { _ in originalReply.fulfill() }
    bridge.attach(second)
    XCTAssertNil(first.handlers[methods]); XCTAssertNil(first.handlers[events])
    XCTAssertNotNil(second.handlers[methods]); XCTAssertNotNil(second.handlers[events])
    second.call(events, "listen") { _ in }
    let codec = FlutterStandardMethodCodec.sharedInstance()
    staleStream(codec.encodeMethodCall(FlutterMethodCall(methodName: "cancel", arguments: nil))) { _ in }
    bridge.didFail()
    XCTAssertEqual(second.outbound.count, 1)
    staleStream(codec.encodeMethodCall(FlutterMethodCall(methodName: "listen", arguments: nil))) { _ in }
    bridge.didFail()
    XCTAssertEqual(second.outbound.count, 2); XCTAssertTrue(first.outbound.isEmpty)
    let replacementReply = expectation(description: "Replacement methods registered")
    second.call(methods, "pendingSignals") { _ in replacementReply.fulfill() }
    wait(for: [originalReply, replacementReply], timeout: 3)
    bridge.attach(second) // Same messenger also supports reattachment.
    XCTAssertNotNil(second.handlers[methods]); XCTAssertNotNil(second.handlers[events])
  }
}

private final class ApnsMessenger: NSObject, FlutterBinaryMessenger {
  var handlers: [String: FlutterBinaryMessageHandler] = [:]
  var outbound: [String] = []
  private var connection: Int64 = 0
  func send(onChannel channel: String, message: Data?) { outbound.append(channel) }
  func send(onChannel channel: String, message: Data?, binaryReply callback: FlutterBinaryReply?) {
    outbound.append(channel); callback?(nil)
  }
  func setMessageHandlerOnChannel(_ channel: String,
      binaryMessageHandler handler: FlutterBinaryMessageHandler?) -> FlutterBinaryMessengerConnection {
    handlers[channel] = handler; connection += 1; return connection
  }
  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {}
  func call(_ channel: String, _ method: String, reply: @escaping FlutterBinaryReply) {
    guard let handler = handlers[channel] else { XCTFail("Missing registration"); return }
    handler(FlutterStandardMethodCodec.sharedInstance().encodeMethodCall(
      FlutterMethodCall(methodName: method, arguments: nil)), reply)
  }
}

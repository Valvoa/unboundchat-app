// SPDX-License-Identifier: MIT
import Flutter
import UIKit
import XCTest
@testable import Runner

// The real FlutterMethodChannel and standard codec forward into the production
// owner. Only the engine carrier is local; UIKit setters below are actual.
private final class RecoveryClipboardMessenger: NSObject, FlutterBinaryMessenger {
  private var handler: FlutterBinaryMessageHandler?
  private var nextConnection: Int64 = 0
  func send(onChannel channel: String, message: Data?) {
    XCTFail("Unexpected fixture outbound channel send")
  }
  func send(onChannel channel: String, message: Data?, binaryReply callback: FlutterBinaryReply?) {
    XCTFail("Unexpected fixture outbound channel send")
  }
  func setMessageHandlerOnChannel(_ channel: String,
      binaryMessageHandler handler: FlutterBinaryMessageHandler?) -> FlutterBinaryMessengerConnection {
    XCTAssertEqual(channel, RecoveryClipboardChannel.name)
    self.handler = handler
    nextConnection += 1
    return nextConnection
  }
  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {
    if connection == nextConnection { handler = nil }
  }
  func call(_ method: String, arguments: Any? = nil, result: @escaping FlutterResult) {
    guard let original = handler else {
      XCTFail("Native callback channel missing: manual fallback would be possible")
      return
    }
    let codec = FlutterStandardMethodCodec.sharedInstance()
    original(codec.encodeMethodCall(FlutterMethodCall(methodName: method, arguments: arguments))) { data in
      guard let data else {
        XCTFail("Native callback unexpectedly returned NotImplemented")
        return
      }
      result(codec.decodeEnvelope(data))
    }
  }
}

final class RecoveryClipboardTests: XCTestCase {
  private func privateBoard() -> UIPasteboard {
    let board = UIPasteboard.withUniqueName()
    addTeardownBlock { UIPasteboard.remove(withName: board.name) }
    return board
  }
  private func copy(_ owner: RecoveryClipboardChannel, _ phrase: String = "Synthetic phrase") -> FlutterMethodCall {
    FlutterMethodCall(methodName: "writeRecovery", arguments: ["phrase": phrase, "epoch": owner.epoch])
  }

  func testActualSetterReceivesLocalOnlyExactExpiryAndReceiptNeverContainsPhrase() {
    let board = privateBoard()
    let now = Date()
    var options = [UIPasteboard.OptionsKey: Any]()
    var writes = 0
    let owner = RecoveryClipboardChannel(pasteboard: board, now: { now }, write: { items, supplied in
      writes += 1
      options = supplied
      board.setItems(items, options: supplied)
    })
    var reply: [String: Any]?
    owner.handle(copy(owner)) { reply = $0 as? [String: Any] }
    XCTAssertEqual(writes, 1)
    XCTAssertEqual(board.string, "Synthetic phrase")
    XCTAssertEqual(options[.localOnly] as? Bool, true)
    XCTAssertEqual(options[.expirationDate] as? Date, now.addingTimeInterval(60))
    XCTAssertEqual(Set(reply?.keys.map { $0 } ?? []), ["version", "epoch", "expiry", "seconds", "copy"])
    XCTAssertEqual(reply?["epoch"] as? String, owner.epoch)
    XCTAssertEqual(reply?["expiry"] as? String, "systemItemExpiry")
    XCTAssertEqual(reply?["seconds"] as? Int, 60)
    XCTAssertEqual((reply?["copy"] as? String)?.count, 32)
    var closed: Bool?
    owner.close { closed = $0 }
    XCTAssertEqual(closed, true)
    XCTAssertEqual(board.string, "Synthetic phrase", "Close does not globally clear or undo OS item expiry")
  }

  func testMalformedOrForeignEpochRefusesBeforeActualSetter() {
    var writes = 0
    let owner = RecoveryClipboardChannel(pasteboard: privateBoard(), write: { _, _ in writes += 1 })
    let arguments: [[String: Any]] = [
      [:], ["phrase": "Synthetic phrase", "epoch": "foreign"],
      ["phrase": "", "epoch": owner.epoch],
      ["phrase": "Synthetic\nphrase", "epoch": owner.epoch],
      ["phrase": String(repeating: "x", count: 8193), "epoch": owner.epoch],
      ["phrase": "Synthetic phrase", "epoch": owner.epoch, "seconds": 1],
    ]
    for args in arguments {
      owner.handle(FlutterMethodCall(methodName: "writeRecovery", arguments: args)) {
        XCTAssertEqual(($0 as? FlutterError)?.code, "clipboard_arguments")
      }
    }
    XCTAssertEqual(writes, 0)
  }

  func testOriginalResultDeliveryIsJoinedBeforeCloseAndNewAdmission() {
    let board = privateBoard()
    var deliveries = [() -> Void]()
    let owner = RecoveryClipboardChannel(pasteboard: board, deliver: { deliveries.append($0) })
    var replied = 0, closed = 0
    owner.handle(copy(owner)) { response in
      XCTAssertNotNil(response as? [String: Any]); replied += 1
    }
    XCTAssertEqual(board.string, "Synthetic phrase", "Genuine setter already published OS-owned items")
    XCTAssertEqual(replied, 0)
    owner.close { joined in XCTAssertTrue(joined); closed += 1 }
    owner.handle(copy(owner, "Synthetic replacement")) {
      XCTAssertEqual(($0 as? FlutterError)?.code, "clipboard_unavailable")
    }
    XCTAssertEqual(closed, 0)
    XCTAssertEqual(deliveries.count, 1)
    deliveries.removeFirst()()
    XCTAssertEqual(replied, 1)
    XCTAssertEqual(closed, 1)
    owner.close { joined in XCTAssertTrue(joined); closed += 1 }
    XCTAssertEqual(closed, 2)
    XCTAssertEqual(board.string, "Synthetic phrase")
  }

  func testFailureAfterRealPublicationRetainsUnknownAndNeverReplays() {
    enum PublicationFailure: Error { case unknown }
    let board = privateBoard()
    var writes = 0
    let owner = RecoveryClipboardChannel(pasteboard: board, write: { items, options in
      writes += 1
      board.setItems(items, options: options)
      throw PublicationFailure.unknown
    })
    owner.handle(copy(owner)) {
      XCTAssertEqual(($0 as? FlutterError)?.code, "clipboard_write_unknown")
    }
    owner.handle(copy(owner, "Synthetic replacement")) {
      XCTAssertEqual(($0 as? FlutterError)?.code, "clipboard_unavailable")
    }
    owner.close { XCTAssertFalse($0, "Unknown publication cannot be reported as a clean close") }
    XCTAssertEqual(writes, 1)
    XCTAssertEqual(board.string, "Synthetic phrase")
  }

  func testPendingReplacementJoinsOriginalActualResultBeforeClose() {
    let board = privateBoard()
    var deliveries = [() -> Void]()
    let original = RecoveryClipboardChannel(pasteboard: board, deliver: { deliveries.append($0) })
    var originalResults = 0
    original.handle(copy(original)) { _ in originalResults += 1 }
    original.beginClosing()
    var replacementWrites = 0
    let replacement = RecoveryClipboardChannel(pasteboard: board, prior: original, write: { items, options in
      replacementWrites += 1
      board.setItems(items, options: options)
    })
    original.close { replacement.finishPrior(clean: $0) }
    replacement.handle(FlutterMethodCall(methodName: "capabilities", arguments: nil)) {
      XCTAssertEqual(($0 as? FlutterError)?.code, "clipboard_unavailable")
    }
    replacement.handle(copy(replacement, "Synthetic replacement")) {
      XCTAssertEqual(($0 as? FlutterError)?.code, "clipboard_unavailable")
    }
    var replacementCloses = 0
    replacement.close { XCTAssertTrue($0); replacementCloses += 1 }
    XCTAssertEqual(replacementWrites, 0)
    XCTAssertEqual(originalResults, 0)
    XCTAssertEqual(replacementCloses, 0)
    XCTAssertEqual(board.string, "Synthetic phrase")
    deliveries.removeFirst()()
    XCTAssertEqual(originalResults, 1)
    XCTAssertEqual(replacementCloses, 1)
    XCTAssertFalse(replacement.isAwaitingPrior)
    XCTAssertEqual(board.string, "Synthetic phrase")
  }

  func testSameMessengerBarrierSurvivesPriorCloseAndThirdEngineRebinding() {
    let board = privateBoard()
    var deliveries = [() -> Void]()
    let original = RecoveryClipboardChannel(pasteboard: board, deliver: { deliveries.append($0) })
    let firstMessenger = RecoveryClipboardMessenger()
    original.attach(firstMessenger)
    var originalResults = 0
    firstMessenger.call("writeRecovery", arguments: ["phrase": "Synthetic phrase", "epoch": original.epoch]) {
      XCTAssertNotNil($0 as? [String: Any]); originalResults += 1
    }
    // Same ordering as AppDelegate: detach old, install the barrier, then join.
    original.beginClosing()
    var replacementWrites = 0
    let replacement = RecoveryClipboardChannel(pasteboard: board, prior: original, write: { items, options in
      replacementWrites += 1
      board.setItems(items, options: options)
    })
    replacement.attach(firstMessenger)
    original.close { replacement.finishPrior(clean: $0) }
    firstMessenger.call("capabilities") {
      XCTAssertEqual(($0 as? FlutterError)?.code, "clipboard_unavailable")
    }
    let thirdMessenger = RecoveryClipboardMessenger()
    // Reuse one bounded pending owner; the original join is never discarded.
    replacement.detachChannel()
    replacement.attach(thirdMessenger)
    thirdMessenger.call("writeRecovery", arguments: ["phrase": "Synthetic replacement", "epoch": replacement.epoch]) {
      XCTAssertEqual(($0 as? FlutterError)?.code, "clipboard_unavailable")
    }
    XCTAssertEqual(replacementWrites, 0)
    XCTAssertEqual(originalResults, 0)
    XCTAssertTrue(replacement.isAwaitingPrior)
    deliveries.removeFirst()()
    XCTAssertEqual(originalResults, 1)
    XCTAssertFalse(replacement.isAwaitingPrior)
    thirdMessenger.call("capabilities") {
      XCTAssertEqual(($0 as? [String: Any])?["epoch"] as? String, replacement.epoch)
    }
    thirdMessenger.call("writeRecovery", arguments: ["phrase": "Synthetic replacement", "epoch": replacement.epoch]) {
      XCTAssertNotNil($0 as? [String: Any])
    }
    XCTAssertEqual(replacementWrites, 1)
    XCTAssertEqual(board.string, "Synthetic replacement")
    replacement.close { XCTAssertTrue($0) }
  }

  func testUnknownPriorCannotActivateNewMessengerOrMintAReadyOwner() {
    enum PublicationFailure: Error { case unknown }
    let board = privateBoard()
    let original = RecoveryClipboardChannel(pasteboard: board, write: { items, options in
      board.setItems(items, options: options)
      throw PublicationFailure.unknown
    })
    original.handle(copy(original)) {
      XCTAssertEqual(($0 as? FlutterError)?.code, "clipboard_write_unknown")
    }
    original.beginClosing()
    var replacementWrites = 0
    let replacement = RecoveryClipboardChannel(pasteboard: board, prior: original, write: { _, _ in replacementWrites += 1 })
    let messenger = RecoveryClipboardMessenger()
    replacement.attach(messenger)
    original.close { replacement.finishPrior(clean: $0) }
    messenger.call("capabilities") {
      XCTAssertEqual(($0 as? FlutterError)?.code, "clipboard_unavailable")
    }
    messenger.call("writeRecovery", arguments: ["phrase": "Synthetic replacement", "epoch": replacement.epoch]) {
      XCTAssertEqual(($0 as? FlutterError)?.code, "clipboard_unavailable")
    }
    replacement.close { XCTAssertFalse($0) }
    XCTAssertEqual(replacementWrites, 0)
    XCTAssertEqual(board.string, "Synthetic phrase")
  }

  func testWaiterRefusalIsNotAJoinAcknowledgementForReplacement() {
    let board = privateBoard()
    var deliveries = [() -> Void]()
    let original = RecoveryClipboardChannel(pasteboard: board, deliver: { deliveries.append($0) })
    original.handle(copy(original)) { XCTAssertNotNil($0 as? [String: Any]) }
    var originalCloses = 0
    for _ in 0..<8 { original.close { XCTAssertTrue($0); originalCloses += 1 } }
    let replacement = RecoveryClipboardChannel(pasteboard: board, prior: original)
    original.close { joined in
      XCTAssertFalse(joined)
      replacement.finishPrior(clean: joined)
    }
    XCTAssertTrue(replacement.isAwaitingPrior)
    var replacementCloses = 0
    replacement.close { _ in replacementCloses += 1 }
    XCTAssertEqual(replacementCloses, 0)
    deliveries.removeFirst()()
    XCTAssertEqual(originalCloses, 8)
    XCTAssertEqual(replacementCloses, 0, "Overflow did not acquire an original join callback")
    replacement.handle(FlutterMethodCall(methodName: "capabilities", arguments: nil)) {
      XCTAssertEqual(($0 as? FlutterError)?.code, "clipboard_unavailable")
    }
    XCTAssertEqual(board.string, "Synthetic phrase")
  }

  // These are actual OS API drills, not options-only mock credit. They require
  // an explicitly owned fresh simulator clipboard namespace; no skip-to-green.
  private func ownedGeneralBoard() throws -> UIPasteboard {
    enum FixtureAdmission: Error { case requiresOwnedSimulator }
    #if targetEnvironment(simulator)
    guard ProcessInfo.processInfo.environment["UNBOUND_RECOVERY_CLIPBOARD_OWNED_NAMESPACE"] == "1" else {
      throw FixtureAdmission.requiresOwnedSimulator
    }
    return UIPasteboard.general
    #else
    throw FixtureAdmission.requiresOwnedSimulator
    #endif
  }

  func testGeneralPasteboardOriginalOSItemExpiresAtSixtySecondsAfterOwnerClose() throws {
    let board = try ownedGeneralBoard()
    let owner = RecoveryClipboardChannel(pasteboard: board)
    owner.handle(copy(owner)) { XCTAssertNotNil($0 as? [String: Any]) }
    owner.close { XCTAssertTrue($0) }
    let expired = expectation(description: "Actual OS-owned item expiry")
    DispatchQueue.main.asyncAfter(deadline: .now() + 62) {
      XCTAssertFalse(board.hasStrings)
      expired.fulfill()
    }
    wait(for: [expired], timeout: 65)
  }

  func testGeneralPasteboardOSExpiryPreservesUnrelatedReplacement() throws {
    let board = try ownedGeneralBoard()
    let owner = RecoveryClipboardChannel(pasteboard: board)
    owner.handle(copy(owner)) { XCTAssertNotNil($0 as? [String: Any]) }
    board.setItems([["public.utf8-plain-text": "Synthetic unrelated"]], options: [.localOnly: true])
    owner.close { XCTAssertTrue($0) }
    let preserved = expectation(description: "Original expiry does not clear replacement")
    DispatchQueue.main.asyncAfter(deadline: .now() + 62) {
      XCTAssertEqual(board.string, "Synthetic unrelated")
      preserved.fulfill()
    }
    wait(for: [preserved], timeout: 65)
  }

  func testGeneralPasteboardStaggeredNativeCopiesExpireOnlyNewestItem() throws {
    let board = try ownedGeneralBoard()
    let owner = RecoveryClipboardChannel(pasteboard: board)
    owner.handle(copy(owner, "Synthetic first")) { XCTAssertNotNil($0 as? [String: Any]) }
    let completed = expectation(description: "Actual staggered OS item lifetimes")
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
      owner.handle(self.copy(owner, "Synthetic second")) { XCTAssertNotNil($0 as? [String: Any]) }
      owner.close { XCTAssertTrue($0) }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 62) {
      XCTAssertEqual(board.string, "Synthetic second")
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 92) {
      XCTAssertFalse(board.hasStrings)
      completed.fulfill()
    }
    wait(for: [completed], timeout: 95)
  }
}

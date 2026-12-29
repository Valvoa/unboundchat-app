// SPDX-License-Identifier: MIT
import Flutter
import UIKit

/// Owns one native setter and its actual Flutter completion. Expiry is attached
/// to OS pasteboard items, never implemented as a delayed global clear.
final class RecoveryClipboardChannel {
  static let name = "com.marko.unboundchat/recovery_clipboard"
  let epoch = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
  private let now: () -> Date
  private let write: ([[String: Any]], [UIPasteboard.OptionsKey: Any]) throws -> Void
  private let deliver: (@escaping () -> Void) -> Void
  private var channel: FlutterMethodChannel?
  private var inFlight = false
  private var closing = false
  private var unknown = false
  private var prior: RecoveryClipboardChannel?
  private var closeOutcome: Bool?
  private var closeWaiters = [(Bool) -> Void]()

  init(
    pasteboard: UIPasteboard = .general,
    prior: RecoveryClipboardChannel? = nil,
    now: @escaping () -> Date = Date.init,
    write: (([[String: Any]], [UIPasteboard.OptionsKey: Any]) throws -> Void)? = nil,
    deliver: @escaping (@escaping () -> Void) -> Void = { $0() }
  ) {
    self.prior = prior
    self.now = now
    self.write = write ?? { pasteboard.setItems($0, options: $1) }
    self.deliver = deliver
  }

  func attach(_ messenger: FlutterBinaryMessenger) {
    precondition(Thread.isMainThread)
    guard channel == nil else { return }
    let installed = FlutterMethodChannel(name: Self.name, binaryMessenger: messenger)
    channel = installed
    installed.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "clipboard_unavailable", message: nil, details: nil))
        return
      }
      self.handle(call, result: result)
    }
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    // Flutter platform handlers execute on the platform thread. Refuse a
    // misplaced direct call; do not queue an unbounded sensitive payload.
    guard Thread.isMainThread else {
      result(FlutterError(code: "clipboard_thread", message: nil, details: nil))
      return
    }
    guard prior == nil, !closing, !unknown, !inFlight else {
      result(FlutterError(code: "clipboard_unavailable", message: nil, details: nil))
      return
    }
    let response: Any
    if call.method == "capabilities" {
      guard call.arguments == nil || call.arguments is NSNull else {
        result(FlutterError(code: "clipboard_arguments", message: nil, details: nil))
        return
      }
      response = receipt()
    } else if call.method == "writeRecovery" {
      guard let args = call.arguments as? [String: Any], args.count == 2,
        let phrase = args["phrase"] as? String,
        let originalEpoch = args["epoch"] as? String, originalEpoch == epoch,
        !phrase.isEmpty, phrase.utf8.count <= 8192,
        !phrase.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
      else {
        result(FlutterError(code: "clipboard_arguments", message: nil, details: nil))
        return
      }
      inFlight = true
      let admitted = now()
      let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
      do {
        try write([["public.utf8-plain-text": phrase]], [
          .localOnly: true,
          .expirationDate: admitted.addingTimeInterval(60),
        ])
        var written = receipt()
        written["copy"] = nonce
        response = written
      } catch {
        // A forwarding setter can fail after actual publication. Never retry
        // through another clipboard API, log content or claim it did not write.
        unknown = true
        response = FlutterError(code: "clipboard_write_unknown", message: nil, details: nil)
      }
    } else {
      result(FlutterMethodNotImplemented)
      return
    }
    inFlight = true
    // Capture only the bounded receipt, never the phrase, until result delivery.
    deliver { [self] in
      result(response)
      inFlight = false
      finishCloseIfJoined()
    }
  }

  /// Pending replacements retain the exact old owner, not a fresh copy permit.
  var isAwaitingPrior: Bool { prior != nil }

  /// Detaches the old registration before a same-messenger barrier is installed.
  /// Main-thread serialization permits no queued operation to enter this gap.
  func beginClosing() {
    precondition(Thread.isMainThread)
    closing = true
    detachChannel()
  }

  /// Rebinds a still-refusing barrier without allocating another chain of owners.
  /// The actual original prior callback remains owned through repeated engines.
  func detachChannel() {
    precondition(Thread.isMainThread)
    channel?.setMethodCallHandler(nil)
    channel = nil
  }

  /// Settles only the captured prior owner's actual close. A false callback from
  /// bounded waiter refusal is uncertainty, not a physical-join acknowledgement.
  func finishPrior(clean: Bool) {
    precondition(Thread.isMainThread)
    guard let original = prior else { return }
    guard original.closeOutcome != nil else {
      unknown = true
      return  // Retain original debt; never activate or claim a clean join.
    }
    prior = nil
    if !clean { unknown = true }
    finishCloseIfJoined()
  }

  /// Closes admission and joins the original setter/result callback. It does
  /// not clear clipboard data or cancel the item's original OS expiry.
  func close(_ completion: @escaping (Bool) -> Void) {
    beginClosing()
    if let outcome = closeOutcome { completion(outcome); return }
    guard closeWaiters.count < 8 else { completion(false); return }
    closeWaiters.append(completion)
    finishCloseIfJoined()
  }

  private func finishCloseIfJoined() {
    guard closing, prior == nil, !inFlight, closeOutcome == nil else { return }
    let outcome = !unknown
    closeOutcome = outcome
    let waiters = closeWaiters
    closeWaiters.removeAll()
    for completion in waiters { completion(outcome) }
  }

  private func receipt() -> [String: Any] {
    ["version": 1, "epoch": epoch, "expiry": "systemItemExpiry", "seconds": 60]
  }
}

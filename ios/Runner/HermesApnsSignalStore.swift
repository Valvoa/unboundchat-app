// SPDX-License-Identifier: MIT
import Foundation
import CoreFoundation
import Darwin
import os.log

/// A bounded, backup-excluded hint journal. Its serial queue owns real writes,
/// fsync, rename and directory settlement before any native callback completes.
final class HermesApnsSignalStore {
  static let maximumRecords = 64
  static let maximumBytes = 65536
  static let maximumInFlightOperations = 64
  private let directory: URL
  private let file: URL
  private let queue = DispatchQueue(label: "com.marko.unboundchat.hermes_apns.store")
  private var failed = false
  private let admission = NSLock()
  private var inFlight = 0
  private var resyncRequested = false
  private var directoryFailure: DirectorySettlementFailure?
  private let synchronizeDescriptor: (Int32) -> Int32
  private let closeDescriptor: (Int32) -> Int32
  private let diagnostic: (String, Int) -> Void
  private let beforePublication: () throws -> Void

  init(directory: URL,
       diagnostic: @escaping (String, Int) -> Void = { code, count in
         os_log("%{public}@ count=%d", log: .default, type: .error, code, count)
       }, beforePublication: @escaping () throws -> Void = {},
       synchronizeDescriptor: @escaping (Int32) -> Int32 = { Darwin.fsync($0) },
       closeDescriptor: @escaping (Int32) -> Int32 = { Darwin.close($0) }) {
    self.diagnostic = diagnostic
    self.directory = directory
    self.file = directory.appendingPathComponent("signals.json")
    self.beforePublication = beforePublication
    self.synchronizeDescriptor = synchronizeDescriptor
    self.closeDescriptor = closeDescriptor
  }

  static func applicationStore() -> HermesApnsSignalStore {
    let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return HermesApnsSignalStore(directory: root.appendingPathComponent("hermes_apns", isDirectory: true))
  }

  enum Failure: Error { case invalid, unavailable, uncertain }

  static func handlesPayload(_ payload: [AnyHashable: Any]) -> Bool {
    payload["event_type"] as? String == "unbound_relay_event" || payload["v"] != nil ||
      serverAlert(payload) != nil
  }

  /// Match the Dart server-alert decoder and discard APNs presentation fields.
  static func serverAlert(_ payload: [AnyHashable: Any]) -> [String: String]? {
    guard payload["v"] == nil, payload["event_type"] == nil,
      let binding = payload["binding"] as? String,
      binding.range(of: #"\Agw-[A-Za-z0-9_-]{1,80}\z"#, options: .regularExpression) != nil,
      let event = payload["event"] as? String,
      ["server_offline", "server_recovered", "server_outage_summary"].contains(event),
      let time = integer(payload["time"]) else { return nil }
    return ["binding": binding, "event": event, "time": time]
  }

  /// Ignore provider presentation fields; persist only this exact opaque tuple.
  static func signal(_ payload: [AnyHashable: Any], tap: Bool) -> [String: String]? {
    guard let cursor = integer(payload["cursor"]) else { return nil }
    var result = ["type": tap ? "tap" : "wake", "event_type": "unbound_relay_event", "cursor": cursor]
    if payload["v"] != nil {
      guard integer(payload["v"]) == "1",
        let binding = payload["binding"] as? String,
        let device = payload["device"] as? String,
        let epoch = integer(payload["epoch"]), epoch != "0",
        validE2e(binding, "e2e", "e2e:\(device):\(epoch):\(cursor)", cursor) else { return nil }
      result["gateway_id"] = binding
      result["channel_id"] = "e2e"
      result["event_id"] = "e2e:\(device):\(epoch):\(cursor)"
      result["transport"] = "e2e_v1"
    } else {
      guard payload["event_type"] as? String == "unbound_relay_event" else { return nil }
      for key in ["gateway_id", "channel_id", "event_id"] {
        guard let value = payload[key] as? String, validID(value) else { return nil }
        result[key] = value
      }
      guard result["channel_id"] != "e2e" else { return nil }
    }
    return result
  }

  private static func integer(_ value: Any?) -> String? {
    let text: String
    if let value = value as? String { text = value }
    else if let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() {
      text = value.stringValue
    } else { return nil }
    guard validCursor(text), let number = UInt64(text), String(number) == text else { return nil }
    return text
  }

  private static func validE2e(_ binding: String, _ channel: String, _ event: String, _ cursor: String) -> Bool {
    let parts = event.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    guard validID(binding), validID(event), integer(cursor) == cursor,
      channel == "e2e", binding.range(of: "^gw-[A-Za-z0-9_-]{1,80}$", options: .regularExpression) != nil,
      parts.count == 4, parts[0] == "e2e",
      parts[1].range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil,
      let epoch = integer(parts[2]), epoch != "0", parts[3] == cursor else { return false }
    return true
  }

  private static func validID(_ value: String) -> Bool {
    !value.isEmpty && value.unicodeScalars.count <= 200 &&
      !value.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
  }

  private static func validCursor(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 16 && value.utf8.allSatisfy { $0 >= 48 && $0 <= 57 } &&
      (UInt64(value).map { $0 <= 9007199254740991 } ?? false)
  }

  private static func validRecord(_ value: [String: String]) -> Bool {
    guard let nonce = value["nonce"], UUID(uuidString: nonce)?.uuidString.lowercased() == nonce else { return false }
    if value["type"] == "resync" { return value.count == 2 }
    let e2e = value["transport"] == "e2e_v1"
    guard value.count == (e2e ? 8 : 7), (e2e || value["transport"] == nil), value["type"] == "wake" || value["type"] == "tap",
      value["event_type"] == "unbound_relay_event",
      let gateway = value["gateway_id"], validID(gateway),
      let channel = value["channel_id"], validID(channel),
      let event = value["event_id"], validID(event),
      let cursor = value["cursor"], validCursor(cursor) else { return false }
    return e2e ? validE2e(gateway, channel, event, cursor) : channel != "e2e"
  }

  private static func key(_ value: [String: String]) -> [String] {
    value["type"] == "resync" ? ["resync"] :
      ["transport", "event_type", "gateway_id", "channel_id", "event_id", "cursor"].map { value[$0] ?? "" }
  }

  func capture(_ signal: [String: String], completion: @escaping (Result<[String: String], Error>) -> Void) {
    perform(completion) {
      var candidate = signal
      candidate["nonce"] = UUID().uuidString.lowercased()
      guard Self.validRecord(candidate) else { throw Failure.invalid }
      var records = try self.read()
      if let index = records.firstIndex(where: { Self.key($0) == Self.key(candidate) }) {
        let original = records[index]
        // A duplicate or less specific wake cannot replace an owned tap/nonce.
        if original["type"] == "tap" || original["type"] == candidate["type"] { return original }
        records.remove(at: index)
        records.append(candidate)
      } else {
        records.append(candidate)
      }
      let overflow = try Self.conserveBudget(&records)
      try self.publish(records)
      if overflow { self.diagnostic("apns.journal.overflow", records.count) }
      // New taps are appended last and budget eviction always removes older
      // wakes first, then the oldest tap. Even an all-tap journal stays bounded.
      return records.contains(candidate) ? candidate : records.first(where: { $0["type"] == "resync" })!
    }
  }

  func pending(completion: @escaping (Result<[[String: String]], Error>) -> Void) {
    perform(completion) { try self.read() }
  }

  func acknowledge(_ original: [String: String], completion: @escaping (Result<Bool, Error>) -> Void) {
    perform(completion) {
      guard Self.validRecord(original) else { throw Failure.invalid }
      var records = try self.read()
      guard let index = records.firstIndex(of: original) else { return false }
      records.remove(at: index)
      try self.publish(records)
      return true
    }
  }

  private func perform<T>(_ completion: @escaping (Result<T, Error>) -> Void, _ operation: @escaping () throws -> T) {
    admission.lock()
    guard inFlight < Self.maximumInFlightOperations else {
      // One bounded debt bit, not another queued closure/native operation. The
      // refused capture never receives a durable-success acknowledgment.
      resyncRequested = true
      admission.unlock()
      completion(.failure(Failure.unavailable))
      return
    }
    inFlight += 1
    admission.unlock()
    queue.async {
      let result: Result<T, Error>
      do {
        guard !self.failed else { throw Failure.uncertain }
        try self.settleResyncDebt()
        result = .success(try operation())
      } catch {
        self.diagnostic("apns_store_unavailable", 1)
        result = .failure(error)
      }
      DispatchQueue.main.async {
        // Retain admission through the actual callback, including reentry.
        defer {
          self.admission.lock()
          self.inFlight -= 1
          self.admission.unlock()
        }
        completion(result)
      }
    }
  }

  private func settleResyncDebt() throws {
    admission.lock()
    let requested = resyncRequested
    resyncRequested = false
    admission.unlock()
    guard requested else { return }
    do {
      var records = try read()
      if !records.contains(where: { $0["type"] == "resync" }) {
        records.append(["type": "resync", "nonce": UUID().uuidString.lowercased()])
        try Self.conserveBudget(&records)
        try publish(records)
      }
    } catch {
      admission.lock()
      resyncRequested = true
      admission.unlock()
      throw error
    }
  }

  private func read() throws -> [[String: String]] {
    let canonical = try readCanonical()
    guard FileManager.default.fileExists(atPath: directory.path) else { return canonical }
    guard let entries = FileManager.default.enumerator(at: directory,
      includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsSubdirectoryDescendants]) else {
      throw Failure.unavailable
    }
    var candidates = [URL]()
    while let entry = entries.nextObject() as? URL {
      if entry.lastPathComponent == "signals.json" { continue }
      let name = entry.deletingPathExtension().lastPathComponent
      guard entry.pathExtension == "json", name.hasPrefix("pending-"),
        UUID(uuidString: String(name.dropFirst(8))) != nil, candidates.count < Self.maximumRecords else {
        throw Failure.invalid // Preserve unknown files; no arbitrary sweep.
      }
      candidates.append(entry)
    }
    guard !candidates.isEmpty else { return canonical }
    // A closed-before-rename candidate is evidence of missed local hints, never
    // permission. Conservatively retain every proven original tap and a full
    // resync marker; serialize recovery before admitting another mutation.
    var merged = canonical
    var incomplete = 0
    for candidate in candidates {
      let recovered = try readCandidate(candidate)
      if recovered.incomplete { incomplete += 1 }
      for record in recovered.records {
        if let index = merged.firstIndex(where: { Self.key($0) == Self.key(record) }) {
          if merged[index]["type"] != "tap" && record["type"] == "tap" { merged[index] = record }
        } else { merged.append(record) }
      }
    }
    if !merged.contains(where: { $0["type"] == "resync" }) {
      merged.append(["type": "resync", "nonce": UUID().uuidString.lowercased()])
    }
    while merged.count > Self.maximumRecords {
      let index = merged.firstIndex(where: { $0["type"] != "resync" && $0["type"] != "tap" }) ??
        merged.firstIndex(where: { $0["type"] != "resync" })!
      merged.remove(at: index)
    }
    try Self.conserveBudget(&merged)
    try publish(merged) // Includes actual native close and directory sync.
    if incomplete > 0 { diagnostic("apns.journal.degraded", incomplete) }
    do {
      for candidate in candidates { try FileManager.default.removeItem(at: candidate) }
      try synchronizeDirectory()
    } catch { failed = true; throw error }
    return merged
  }

  /// Quarantine malformed owned bytes in place until resync debt and every
  /// recoverable complete record have been durably published. Only then may
  /// read() retire candidates. I/O errors and foreign file types still fail.
  private func readCandidate(_ source: URL) throws -> (records: [[String: String]], incomplete: Bool) {
    let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
    guard attributes[.type] as? FileAttributeType == .typeRegular,
      let size = attributes[.size] as? NSNumber, size.intValue <= Self.maximumBytes else { throw Failure.invalid }
    let bytes = try Data(contentsOf: source)
    do { return (try decodeRecords(bytes), false) }
    catch Failure.invalid {
      // A torn write can contain complete taps before the truncated object.
      // Respect JSON string escaping when finding a complete array prefix.
      var depth = 0; var quoted = false; var escaped = false
      var completePrefix: Int?
      for (index, byte) in bytes.enumerated() {
        if quoted {
          if escaped { escaped = false }
          else if byte == 92 { escaped = true }
          else if byte == 34 { quoted = false }
        } else if byte == 34 { quoted = true }
        else if byte == 91 || byte == 123 { depth += 1 }
        else if byte == 93 || byte == 125 {
          depth -= 1
          if byte == 125 && depth == 1 { completePrefix = index + 1 }
        }
      }
      if let completePrefix {
        var prefix = Data(bytes.prefix(completePrefix)); prefix.append(93)
        do { return (try decodeRecords(prefix), true) }
        catch Failure.invalid { return ([], true) } // Caller durably records loss and logs degradation.
      }
      return ([], true) // Caller durably records loss and logs degradation.
    }
  }

  private func readCanonical() throws -> [[String: String]] {
    guard FileManager.default.fileExists(atPath: file.path) else { return [] }
    return try readRecords(file)
  }

  private func readRecords(_ source: URL) throws -> [[String: String]] {
    let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
    guard attributes[.type] as? FileAttributeType == .typeRegular,
      let size = attributes[.size] as? NSNumber, size.intValue <= Self.maximumBytes else { throw Failure.invalid }
    let bytes = try Data(contentsOf: source)
    return try decodeRecords(bytes)
  }

  private func decodeRecords(_ bytes: Data) throws -> [[String: String]] {
    let decoded: Any
    do { decoded = try JSONSerialization.jsonObject(with: bytes) }
    catch { throw Failure.invalid } // readCandidate owns durable resync and degradation reporting.
    guard bytes.count <= Self.maximumBytes,
      let records = decoded as? [[String: String]],
      records.count <= Self.maximumRecords, records.allSatisfy(Self.validRecord),
      Set(records.compactMap { $0["nonce"] }).count == records.count,
      Set(records.map { Self.key($0).joined(separator: "\u{0}") }).count == records.count
    else { throw Failure.invalid }
    return records
  }

  @discardableResult
  private static func conserveBudget(_ records: inout [[String: String]]) throws -> Bool {
    var bytes = try JSONSerialization.data(withJSONObject: records, options: [.sortedKeys])
    if records.count <= maximumRecords && bytes.count <= maximumBytes { return false }
    if !records.contains(where: { $0["type"] == "resync" }) {
      records.append(["type": "resync", "nonce": UUID().uuidString.lowercased()])
    }
    while records.count > maximumRecords || bytes.count > maximumBytes {
      guard let index = records.firstIndex(where: { $0["type"] == "wake" }) ??
        records.firstIndex(where: { $0["type"] == "tap" }) else { throw Failure.invalid }
      records.remove(at: index)
      bytes = try JSONSerialization.data(withJSONObject: records, options: [.sortedKeys])
    }
    return true
  }

  private func publish(_ records: [[String: String]]) throws {
    do {
      let manager = FileManager.default
      try manager.createDirectory(at: directory, withIntermediateDirectories: true,
        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
      guard try manager.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory else {
        throw Failure.invalid
      }
      var ownedDirectory = directory
      var values = URLResourceValues(); values.isExcludedFromBackup = true
      try ownedDirectory.setResourceValues(values)
      let bytes = try JSONSerialization.data(withJSONObject: records, options: [.sortedKeys])
      guard bytes.count <= Self.maximumBytes else { throw Failure.invalid }
      let temporary = directory.appendingPathComponent("pending-\(UUID().uuidString).json")
      guard manager.createFile(atPath: temporary.path, contents: nil,
        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw Failure.unavailable }
      let handle = try FileHandle(forWritingTo: temporary)
      do { try handle.write(contentsOf: bytes); try handle.synchronize(); try handle.close() }
      catch { try? handle.close(); throw error } // Original failure remains retained below.
      var temporaryURL = temporary
      try temporaryURL.setResourceValues(values)
      try beforePublication()
      guard rename(temporary.path, file.path) == 0 else { throw Failure.unavailable }
      try synchronizeDirectory()
    } catch {
      // Never claim an uncertain rename/fsync settled or delete its preimage.
      failed = true
      throw error
    }
  }
  struct DirectorySettlementFailure: Error {
    let synchronizationErrno: Int32?
    let closeErrno: Int32?
  }

  private func synchronizeDirectory() throws {
    let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY)
    guard descriptor >= 0 else { throw Failure.unavailable }
    let synchronizationResult = synchronizeDescriptor(descriptor)
    let synchronizationError = synchronizationResult == 0 ? nil : errno
    // Close the exact original descriptor once, even if fsync failed. A failed
    // close can have consumed the descriptor: retrying its number is unsafe.
    let closeResult = closeDescriptor(descriptor)
    let closeError = closeResult == 0 ? nil : errno
    if synchronizationError != nil || closeError != nil {
      let failure = DirectorySettlementFailure(
        synchronizationErrno: synchronizationError, closeErrno: closeError)
      directoryFailure = failure // Retained uncertainty; never retry a numeric FD.
      failed = true
      throw failure
    }
  }

}

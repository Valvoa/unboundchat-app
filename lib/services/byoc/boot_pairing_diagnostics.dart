// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:uuid/uuid.dart';

import '../../core/utils/log_ref.dart';
import '../logging/log_fields.dart';

/// One asynchronous attempt has one terminal reporting boundary. Nested proof,
/// mailbox and bounded operations retain context for that owner without emitting
/// additional failures. Standalone calls establish their own boundary.
final class BootPairingDiagnostics {
  BootPairingDiagnostics(this.owner) : operationId = const Uuid().v4();
  static final _zoneKey = Object();
  static BootPairingDiagnostics? get current =>
      Zone.current[_zoneKey] as BootPairingDiagnostics?;
  final String owner;
  String operationId;
  String? clockSource;
  String? clockSkewBucket;
  Object? _cause;
  String? _reason;

  static Future<T> run<T>(String owner, Future<T> Function() action) =>
      current != null
      ? action()
      : runZoned(action, zoneValues: {_zoneKey: BootPairingDiagnostics(owner)});

  void retain(Object error, [String? reason]) {
    if (reason != null || _cause == null) {
      _cause = error;
      _reason = reason;
    }
  }

  bool reports(String operation) =>
      owner == operation || owner == 'mailbox' && operation == 'boot_mailbox';

  String? reasonFor(Object error) => identical(_cause, error) ? _reason : null;
  Map<String, LogValue> get fields => {
    'operationId': LogValue.ref(LogRef.opaque(operationId)),
    if (clockSource != null) 'clockSource': LogValue.token(clockSource!),
    if (clockSkewBucket != null)
      'clockSkewBucket': LogValue.token(clockSkewBucket!),
  };
}

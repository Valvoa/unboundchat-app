// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:uuid/uuid.dart';
import 'hermes_media.dart';

/// A route owns share access after the chooser has returned.
final class HermesMediaExportScope {
  final String id = const Uuid().v4();
  bool _closed = false;
  final Set<void Function()> _listeners = {};
  bool get isClosed => _closed;
  void add(void Function() listener) {
    if (_closed) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }

  void remove(void Function() listener) => _listeners.remove(listener);
  void close() {
    if (_closed) return;
    _closed = true;
    for (final listener in _listeners.toList()) {
      listener();
    }
    _listeners.clear();
  }
}

/// UI completion is separate from proof that native source handles closed.
final class HermesMediaAndroidExportOperation {
  const HermesMediaAndroidExportOperation({
    required this.result,
    required this.settled,
    required this.cancel,
  });
  final Future<HermesMediaExportResult> result;
  final Future<void> settled;
  final void Function() cancel;
}

abstract interface class HermesMediaAndroidExportPort {
  bool get canSave;
  bool get canShare;

  /// Whether another app may be offered a read-only look at a stored file.
  ///
  /// Share and view are one capability natively — both hand out a descriptor
  /// from the private proxy — but they are asked separately so a caller never
  /// has to know that.
  bool get canView;
  HermesMediaAndroidExportOperation start({
    required HermesStoredMedia asset,
    required String source,
    required HermesMediaExportMode mode,
    required HermesMediaExportScope scope,
  });
  Future<void> quiesce();
}

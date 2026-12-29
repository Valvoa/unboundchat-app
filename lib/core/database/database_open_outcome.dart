// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show protected;

/// Remembers how the last attempt to open a database ended.
///
/// Drift opens on the first query and repeats a failed open for the life of
/// the connection. The partition lifecycle needs to tell such a connection
/// from a usable one, and from one nobody asked to open, without a query.
mixin DatabaseOpenOutcome on GeneratedDatabase {
  bool _opened = false;
  bool _openSucceeded = false;
  Object? _openFailure;
  Completer<void>? _opening;
  int _attempts = 0;

  /// Whether a connection reached a current schema. Its start-up writes may
  /// still have failed. A lazy database whose open failed earlier (an
  /// unreadable key, say) holds no native handle and no rows to clean up.
  bool get hasOpened => _opened;

  /// Why the connection last failed to open, or null.
  Object? get openFailure => _openFailure;

  /// Waits for an open that is under way and returns why it failed, or null.
  /// Never starts one, and never waits for a query that has yet to be allowed
  /// to open: closing refuses it.
  Future<Object?> settledOpenFailure() async {
    await _opening?.future;
    return _openFailure;
  }

  /// Called once the schema is current, before the start-up writes.
  @protected
  void recordOpened() => _opened = true;

  /// Follows [open] from the moment nothing but the open itself is left.
  Future<bool> recordOpen(Future<bool> open) async {
    if (_openSucceeded) return open;
    final opening = _opening ??= Completer<void>();
    _attempts++;
    try {
      final result = await open;
      _openSucceeded = true;
      _openFailure = null;
      if (!opening.isCompleted) opening.complete();
      return result;
    } catch (error) {
      if (!_openSucceeded) _openFailure = error;
      // Another query may still open what this one could not. With none left
      // the next one asks again, and drift repeats what cannot heal.
      if (--_attempts == 0 && !opening.isCompleted) {
        _opening = null;
        opening.complete();
      }
      rethrow;
    }
  }
}

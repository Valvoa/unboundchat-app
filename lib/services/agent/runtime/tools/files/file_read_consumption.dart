// SPDX-License-Identifier: MIT
import 'dart:async';

/// Serializes only file-family session-state mutations, releasing failed entries.
class FileReadConsumptionCoordinator {
  Future<void>? _tail;

  Future<T> mutate<T>(Future<T> Function() mutation) async {
    final previous = _tail;
    final released = Completer<void>();
    _tail = released.future;
    try {
      if (previous != null) await previous;
      return await mutation();
    } finally {
      released.complete();
      if (identical(_tail, released.future)) _tail = null;
    }
  }
}

// SPDX-License-Identifier: MIT
part of 'agent_runtime_facade_impl.dart';

/// Append-only chunks are materialized at publication boundaries, rather than
/// recopying the entire answer for every provider delta.
final class _RuntimeTextBuffer {
  _RuntimeTextBuffer(String? initial) {
    if (initial != null) append(initial);
  }
  StringBuffer _chunks = StringBuffer();
  String? _snapshot;

  void append(String delta) {
    if (delta.isEmpty) return;
    _chunks.write(delta);
    _snapshot = null;
  }

  void clear() {
    _chunks = StringBuffer();
    _snapshot = '';
  }

  String get snapshot => _snapshot ??= _chunks.toString();
}

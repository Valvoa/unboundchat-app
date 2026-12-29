// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart' show mapEquals, setEquals;
import 'package:flutter/widgets.dart';

/// Owner method plus message ID, without a closure over an old transcript.
typedef TranscriptRowBuilder = Widget Function(BuildContext context, int id);

/// Independent row subscriptions. Viewport constraints can relayout the list
/// without publishing new message data to unchanged rows.
final class TranscriptRows {
  final _slots = <int, _RowSlot>{};

  /// Publishes only changed inputs. Pass an owner method so retained rows
  /// cannot keep obsolete whole-page snapshots or BuildContexts alive.
  Widget item(int id, List<Object?> inputs, TranscriptRowBuilder render) {
    final slot = _slots.putIfAbsent(id, () => _RowSlot(inputs, render));
    if (!sameTranscriptInputs(slot.inputs, inputs) || slot.render != render) {
      slot.update(inputs, render);
    }
    return _RowScope(id, slot);
  }

  /// Releases rows that left the current transcript window.
  void retain(Iterable<int> ids) {
    final current = ids.toSet();
    _slots.removeWhere((id, slot) {
      if (current.contains(id)) return false;
      slot.dispose();
      return true;
    });
  }

  /// Releases all row subscriptions when the transcript unmounts.
  void dispose() {
    for (final slot in _slots.values) {
      slot.dispose();
    }
    _slots.clear();
  }
}

final class _RowSlot extends ChangeNotifier {
  _RowSlot(this.inputs, this.render);
  List<Object?> inputs;
  TranscriptRowBuilder render;

  void update(List<Object?> next, TranscriptRowBuilder renderer) {
    inputs = next;
    render = renderer;
    notifyListeners();
  }
}

class _RowScope extends InheritedNotifier<_RowSlot> {
  _RowScope(this.rowId, _RowSlot source)
    : super(
        key: ValueKey<(String, int)>(('transcript_row', rowId)),
        notifier: source,
        child: const _Row(),
      );
  final int rowId;
}

class _Row extends StatelessWidget {
  const _Row();

  @override
  Widget build(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<_RowScope>()!;
    return scope.notifier!.render(context, scope.rowId);
  }
}

/// Compares exact nested row inputs without depending on query object identity.
/// Lists can nest; button maps and gap sets contain only value objects.
bool sameTranscriptInputs(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var index = 0; index < a.length; index++) {
      if (!sameTranscriptInputs(a[index], b[index])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) return mapEquals(a, b);
  if (a is Set && b is Set) return setEquals(a, b);
  return a == b;
}

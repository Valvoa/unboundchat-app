// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Subscribe before inspecting durable state so a fast native write cannot be
/// lost between the check and the wait. Host scheduling is not native readiness;
/// the owning test's watchdog bounds hangs, and owner settlement fails early.
Future<void> waitForNativeFixtureSignal(
  Directory root,
  bool Function() ready, {
  Future<Object?>? ownerSettled,
}) async {
  final changes = StreamIterator(root.watch());
  final settled = Object();
  // Observe the owner even when its receipt is already durable. Otherwise a
  // later control-loop error could escape through an unobserved mapped future;
  // the caller still joins that owner during cleanup.
  final owner = ownerSettled?.then<Object>(
    (_) => settled,
    onError: (Object error, StackTrace stack) => (error: error, stack: stack),
  );
  var changed = changes.moveNext();
  try {
    while (!ready()) {
      final signal = await Future.any<Object>([changed, ?owner]);
      // The final native append may precede owner settlement while its watch
      // event is still queued. The durable receipt decides that race.
      if (ready()) return;
      if (signal case (
        error: final Object error,
        stack: final StackTrace stack,
      )) {
        Error.throwWithStackTrace(error, stack);
      }
      if (identical(signal, settled)) {
        throw StateError('native_fixture_owner_settled_before_signal');
      }
      if (signal == false) {
        throw StateError('native_fixture_watch_closed');
      }
      changed = changes.moveNext();
    }
  } finally {
    await changes.cancel();
  }
}

Future<void> waitForCapturedRequest(
  Directory root,
  String kind, {
  Future<Object?>? ownerSettled,
}) => waitForNativeFixtureSignal(root, () {
  final text = File('${root.path}/requests.jsonl').readAsStringSync();
  // appendFile can make a partial final record visible before its newline.
  final complete = text.substring(0, text.lastIndexOf('\n') + 1);
  return const LineSplitter()
      .convert(complete)
      .any((line) => (jsonDecode(line) as Map)['kind'] == kind);
}, ownerSettled: ownerSettled);

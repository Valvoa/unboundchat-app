// SPDX-License-Identifier: MIT
import 'dart:async';

import '../e2e/protocol/protocol.dart';
import 'hermes_e2e_runtime.dart';
import 'hermes_push_signal.dart';

/// Joins the current runtime's catch-up for a captured encrypted wake and
/// returns an owner check for its exact journal ACK, or null to retain it.
///
/// Receipt is the committed, continuous receive prefix of the hinted binding's
/// connector stream; it includes envelopes still awaiting history recovery, so
/// the ACK never waits for the rest of the tick. [released] ends observation.
Future<bool Function()?> catchUpHermesE2eWake(
  HermesPushSignal signal, {
  required HermesE2eRuntime? Function() currentRuntime,
  required Future<void> released,
}) async {
  final runtime = currentRuntime();
  final binding = signal.gatewayId;
  final cursor = signal.cursor;
  final hint = signal.eventId?.split(':');
  if (runtime == null ||
      binding == null ||
      cursor == null ||
      cursor <= 0 ||
      hint == null ||
      hint.length != 4 ||
      hint[3] != cursor.toString()) {
    return null;
  }
  final epoch = int.tryParse(hint[2]);
  if (epoch == null || epoch <= 0) return null;

  final store = SecureProtocolStore(
    identity: runtime.identity,
    binding: binding,
    requireCurrent: runtime.requireCurrent,
  );
  final ownsBinding = runtime.ownsGateway(binding);
  bool current() =>
      identical(currentRuntime(), runtime) &&
      store.isCurrentGeneration &&
      runtime.ownsGateway(binding) == ownsBinding;

  if (!ownsBinding) {
    // A missing route can also mean startup or incomplete recovery.
    final record = await store.readRecord();
    final gone =
        record.state == ProtocolRecordState.retired ||
        record.snapshot?['mailboxRemoved'] == true;
    return gone && current() ? current : null;
  }

  final keys = BindingKeys(
    store.related(ProtocolRecord.authority),
    readOnly: true,
  );
  final endpoint = (await keys.publicDevice())['id'];
  if (endpoint != hint[1] || !current()) return null;

  Future<bool> received() async {
    final state = await store.readSnapshot();
    final list = state['list']?['body'];
    final connector = list?['connector']?['id'];
    final stream = connector == null ? null : state['streams']?[connector];
    return current() &&
        state['mailboxRemoved'] != true &&
        list?['binding'] == binding &&
        list?['epoch'] == epoch &&
        stream?['epoch'] == epoch &&
        (stream?['through'] as int? ?? 0) >= cursor;
  }

  var wakeUp = Completer<void>();
  void notify() {
    if (!wakeUp.isCompleted) wakeUp.complete();
  }

  var stopped = false;
  unawaited(
    released.whenComplete(() {
      stopped = true;
      notify();
    }),
  );
  // Subscribe before the first read so a commit during it is not missed.
  final subscription = store.changes.listen((_) => notify());
  var finished = false;
  final caughtUp = runtime.tick(binding: binding).whenComplete(() {
    finished = true;
    notify();
  });
  try {
    while (true) {
      final settled = finished;
      wakeUp = Completer<void>();
      if (await received()) return current;
      if (stopped || !current()) break;
      if (settled) {
        await caughtUp;
        return null;
      }
      await Future.any([wakeUp.future, caughtUp]);
    }
    return null;
  } finally {
    await subscription.cancel();
    // An early return leaves the catch-up and its errors with the runtime,
    // exactly as for its periodic tick.
    unawaited(caughtUp);
  }
}

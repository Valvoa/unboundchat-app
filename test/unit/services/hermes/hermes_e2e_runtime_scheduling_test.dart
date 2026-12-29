// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_push_wake.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_push_signal.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'received wake can be acknowledged while another binding polls',
    () async {
      await _withRuntime(2, (runtime, mailboxes) async {
        await _start(runtime, 2);
        final slow = mailboxes[0];
        final hinted = mailboxes[1];
        final protocol = (await runtime.gateway(
          hinted.binding,
        )).transport.protocol;
        final endpoint = protocol.endpoint;
        final snapshot = await protocol.store.readSnapshot();
        final epoch = snapshot['list']['body']['epoch'] as int;
        await hinted.reply('device_scope', {
          'endpoint': endpoint,
          'scope': mailboxScope,
        });
        final cursor = hinted.envelopes.last['header']['seq'] as int;
        final wake = HermesPushSignal.wake(
          eventType: 'unbound_relay_event',
          gatewayId: hinted.binding,
          channelId: 'e2e',
          eventId: 'e2e:$endpoint:$epoch:$cursor',
          cursor: cursor,
        );
        final release = slow.holdFetch = Completer<void>();
        final entered = slow.fetchEntered = Completer<void>();
        final polling = runtime.tick();
        final released = Completer<void>();
        try {
          await entered.future;
          final fence = await catchUpHermesE2eWake(
            wake,
            currentRuntime: () => runtime,
            released: released.future,
          ).timeout(const Duration(seconds: 5));
          expect(fence?.call(), isTrue);
          expect(release.isCompleted, isFalse);
        } finally {
          released.complete();
          release.complete();
          await polling;
        }
      });
    },
  );

  test('slow socket admission does not block another binding', () async {
    final release = Completer<void>();
    final entered = Completer<void>();
    var opens = 0;
    await _withRuntime(
      2,
      (runtime, mailboxes) async {
        final starting = _start(runtime, 2);
        try {
          await entered.future;
          await _until(() => mailboxes[1].conversationReads > 0);
          expect(release.isCompleted, isFalse);
          expect(opens, 1);
        } finally {
          release.complete();
          await starting;
        }
        expect(mailboxes.every((m) => m.peakReaders == 1), isTrue);
      },
      beforeConnect: (id) async {
        if (id == 'gw-vector') {
          opens++;
          entered.complete();
          await release.future;
        }
      },
    );
  });

  test(
    'healthy binding sends repeatedly while another reader stalls',
    () async {
      await _withRuntime(2, (runtime, mailboxes) async {
        await _start(runtime, 2);
        final slow = mailboxes[0];
        final healthy = mailboxes[1];
        final release = slow.holdFetch = Completer<void>();
        slow.fetchEntered = Completer<void>();
        final ticks = <Future<void>>[runtime.tick()];
        try {
          await slow.fetchEntered!.future;
          final conversation = (await runtime.repository
              .findLatestE2eConversationId('gw-1'))!;
          for (final text in [
            'first queued message',
            'second queued message',
          ]) {
            await runtime.repository.queueText(
              conversationId: conversation,
              text: text,
            );
            await _until(
              () => healthy.sentText == text,
              step: () => ticks.add(runtime.tick()),
            );
            expect(release.isCompleted, isFalse);
          }
          expect(slow.peakReaders, 1);
          expect(healthy.peakReaders, 1);
          await runtime.stopBinding('gw-vector');
          expect(release.isCompleted, isTrue);
          expect(healthy.closes, 0);
        } finally {
          if (!release.isCompleted) release.complete();
          await Future.wait(ticks);
        }
      });
    },
  );

  test(
    'binding scheduling bounds concurrent opens and drains queued work',
    () async {
      final releases = List.generate(6, (_) => Completer<void>());
      var active = 0;
      var peak = 0;
      final opened = <String>[];
      await _withRuntime(
        6,
        (runtime, mailboxes) async {
          final starting = _start(runtime, 6);
          final ticks = <Future<void>>[];
          try {
            await _until(() => opened.length == 4);
            ticks.add(runtime.tick());
            expect(active, 4);
            releases[0].complete();
            await _until(() => opened.length == 5);
            expect(peak, 4);
            expect(opened.toSet(), hasLength(5));
          } finally {
            for (final release in releases) {
              if (!release.isCompleted) release.complete();
            }
            await starting;
            await Future.wait(ticks);
          }
          expect(opened.toSet(), hasLength(6));
          expect(mailboxes.every((m) => m.conversationReads > 0), isTrue);
          expect(mailboxes.every((m) => m.peakReaders == 1), isTrue);
        },
        beforeConnect: (id) async {
          opened.add(id);
          active++;
          if (active > peak) peak = active;
          final index = id == 'gw-vector' ? 0 : int.parse(id.substring(3));
          await releases[index].future;
          active--;
        },
      );
    },
  );

  test('retiring a queued binding does not wait for unrelated opens', () async {
    final release = Completer<void>();
    var opens = 0;
    await _withRuntime(
      5,
      (runtime, mailboxes) async {
        final starting = _start(runtime, 5);
        Future<void>? stopping;
        var stopped = false;
        try {
          await _until(() => opens == 4);
          stopping = runtime.stopBinding('gw-4').then((_) => stopped = true);
          await _until(() => stopped);
          expect(release.isCompleted, isFalse);
        } finally {
          release.complete();
          await starting;
          await stopping;
        }
        expect(opens, 4);
        expect(mailboxes.last.closes, 0);
      },
      beforeConnect: (_) async {
        opens++;
        await release.future;
      },
    );
  });

  test('close joins active opens and fences queued bindings', () async {
    final release = Completer<void>();
    var opens = 0;
    await _withRuntime(
      6,
      (runtime, mailboxes) async {
        final starting = _start(runtime, 6);
        Future<void>? closing;
        var closed = false;
        try {
          await _until(() => opens == 4);
          closing = runtime.close().then((_) => closed = true);
          await Future<void>.delayed(Duration.zero);
          expect(closed, isFalse);
        } finally {
          release.complete();
          await starting;
          await closing;
        }
        expect(closed, isTrue);
        expect(opens, 4, reason: 'Closed owner must not open queued mailboxes');
        expect(mailboxes.take(4).every((m) => m.closes > 0), isTrue);
        expect(mailboxes.skip(4).every((m) => m.closes == 0), isTrue);
      },
      beforeConnect: (_) async {
        opens++;
        await release.future;
      },
    );
  });
}

Future<void> _withRuntime(
  int count,
  Future<void> Function(
    HermesE2eRuntime runtime,
    List<RuntimeTestMailbox> mailboxes,
  )
  check, {
  Future<void> Function(String)? beforeConnect,
}) async {
  final fixtures = [await runtimeTestFixture()];
  for (var index = 1; index < count; index++) {
    fixtures.add(await runtimeTestFixture(binding: 'gw-$index', reset: false));
  }
  final mailboxes = fixtures.map((f) => f.mailbox).toList();
  final runtime = HermesE2eRuntime(
    identity: const LocalDataIdentity.guest(),
    repository: fixtures.first.runtime.repository,
    requireCurrent: () {},
    connect:
        ({
          required url,
          required binding,
          required endpoint,
          required sign,
          required epoch,
          required routing,
          pairId,
          now,
        }) async {
          await beforeConnect?.call(binding);
          final index = binding == 'gw-vector'
              ? 0
              : int.parse(binding.substring(3));
          return mailboxes[index];
        },
  );
  try {
    await check(runtime, mailboxes);
  } finally {
    await runtime.close();
    for (final f in fixtures) {
      await f.runtime.close();
      await f.runtime.repository.settleIconAssignments();
      await f.db.close();
    }
  }
}

Future<void> _until(bool Function() ready, {void Function()? step}) async {
  final watch = Stopwatch()..start();
  while (!ready() && watch.elapsed < const Duration(seconds: 10)) {
    step?.call();
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(ready(), isTrue, reason: 'Independent binding made no progress');
}

Future<void> _start(HermesE2eRuntime runtime, int count) => runZoned(
  () => runtime.start({
    ...runtimeTestRoutes,
    for (var index = 1; index < count; index++)
      'gw-$index': runtimeTestRoutes['gw-vector'],
  }),
  zoneSpecification: ZoneSpecification(
    createPeriodicTimer: (self, parent, zone, duration, callback) =>
        _ManualTimer(),
  ),
);

class _ManualTimer implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}

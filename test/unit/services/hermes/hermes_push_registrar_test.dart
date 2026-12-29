// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:dio/dio.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/relay_session/src/hermes_push_registrar.dart';
import 'package:unboundchat/services/hermes/relay_session/src/relay_session_context.dart';

import '../../../helpers/test_database.dart';
import 'helpers/hermes_push_test_sources.dart';

void main() {
  final db = createTestDatabase();
  final repository = DriftHermesMessengerRepository(db);
  tearDownAll(db.close);

  testWidgets(
    'source retries back off and cap, then a stream token resets backoff',
    (tester) async {
      final source = FailingPushSource();
      final harness = _Harness(repository);
      final registrar = harness.registrar;
      registrar.start(source);
      await tester.pump();
      expect(source.readCalls, 1);
      for (final (seconds, reads) in [(1, 2), (2, 3), (4, 4), (4, 5)]) {
        await tester.pump(
          Duration(seconds: seconds) - const Duration(milliseconds: 1),
        );
        expect(source.readCalls, reads - 1);
        await tester.pump(const Duration(milliseconds: 1));
        expect(source.readCalls, reads);
      }
      source.changes.add(_newToken);
      await tester.pump();
      expect(registrar.revision, 1);
      source.changes.addError(StateError('synthetic stream failure'));
      await tester.pump();
      expect(harness.errors, ['push_token_watch']);
      await tester.pump(const Duration(seconds: 1));
      expect(source.readCalls, 6);
      harness.dispose();
      unawaited(source.changes.close());
      await tester.pump();
    },
  );

  testWidgets(
    'newer streamed revision supersedes a pending older source read',
    (tester) async {
      final source = RacingPushSource();
      final harness = _Harness(repository);
      harness.registrar.start(source);
      await tester.pump();
      source.changes.add(_newToken);
      await tester.pump();
      source.completeInitial(_oldToken);
      await tester.pump();
      expect(harness.registrar.desiredToken, same(_newToken));
      expect(harness.registrar.revision, 1);
      harness.dispose();
      unawaited(source.changes.close());
      await tester.pump();
    },
  );

  testWidgets(
    'dispose interrupts a pending read and ignores its late completion',
    (tester) async {
      final source = HangingPushSource();
      final harness = _Harness(repository);
      harness.registrar.start(source);
      await tester.pump();
      expect(harness.work, hasLength(1));
      var settled = false;
      unawaited(
        harness.work.single.then((_) {
          settled = true;
        }),
      );
      harness.dispose();
      await tester.pump();
      expect(settled, isTrue);
      source.pending.complete(_oldToken);
      await tester.pump();
      expect(harness.registrar.revision, 0);
      expect(harness.registrar.desiredToken, isNull);
      unawaited(source.changes.close());
      await tester.pump();
    },
  );
}

const _oldToken = HermesPushToken(HermesPushProvider.fcm, 'synthetic-old');
const _newToken = HermesPushToken(HermesPushProvider.fcm, 'synthetic-new');

final class _Harness {
  _Harness(DriftHermesMessengerRepository repository) {
    final context = RelaySessionContext(
      disposed: () => disposed,
      accountUsable: () => !disposed,
      protocol: () => null,
      relay: HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: _dio,
        auth: SessionClientAuth(),
      ),
      repository: repository,
      now: DateTime.now,
      track: (future) {
        work.add(future);
        return future;
      },
      reportError: (_, operation) {
        errors.add(operation);
      },
      liveGatewayIds: () => const [],
      requestOutboxPass: () async {},
      requestTopologyPass: () {},
      verifyIdentity: () {},
      requestCleanup: () async {
        dispose();
      },
      gateways: () => const [],
      trackGatewayWork: (_, future) => future,
      registrationIsCurrent: (_) => !disposed,
      handlePushFailure: (_, _) async {},
    );
    registrar = HermesPushRegistrar(
      context: context,
      retryDelays: const [
        Duration(seconds: 1),
        Duration(seconds: 2),
        Duration(seconds: 4),
      ],
      sourceReadTimeout: const Duration(seconds: 15),
    );
  }

  final Dio _dio = Dio();
  late final HermesPushRegistrar registrar;
  final work = <Future<void>>[];
  final errors = <String>[];
  bool disposed = false;

  void dispose() {
    disposed = true;
    registrar.stop();
    unawaited(registrar.cancelSubscription());
    _dio.close(force: true);
  }
}

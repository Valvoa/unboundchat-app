// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';

import '../../../helpers/model_access_fake.dart';
import 'package:unboundchat/features/byoc/data/model_access_evidence_provider.dart';
import 'package:unboundchat/features/byoc/domain/model_access_choice.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'fixtures.dart';

ModelAccessChoice warningAt(DateTime at) =>
    ModelAccessChoice(
      kind: ModelAccessKind.openRouterKey,
      provider: 'openrouter',
      modelId: 'chosen/model',
      requestId: 'ab' * 16,
      defaultRequestId: 'cd' * 16,
    ).complete(
      state: ModelAccessState.savedUnverified,
      reason: 'no_credit',
      at: at,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'only fresh verify clears a warning; attempts are shared for ten minutes',
    () async {
      final store = MemoryModelStore();
      final at = DateTime.utc(2026, 10, 29);
      store.choices['agent-a'] = warningAt(at);
      store.choices['agent-b'] = warningAt(at);
      final fake = FakeModelCredentials()
        ..verificationState = AgentVerificationState.noCredit;
      final writer = ModelAccessEvidenceWriter(
        store: store,
        storageId: 'agent-a',
        requireCurrent: () {},
        onChanged: () {},
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await Future.wait([
        writer.verifyOnChatOpen(fake.client, at: at),
        writer.verifyOnChatOpen(fake.client, at: at),
      ]);
      expect(
        fake.calls.where((c) => c.body['command'] == 'verify'),
        hasLength(1),
      );
      expect(store.choices['agent-a']!.verificationReason, 'no_credit');
      expect(logs.join(), contains('api.agent_credentials.degraded'));
      expect(logs.join(), contains('reason=no_credit'));
      fake.verificationState = AgentVerificationState.verified;
      await writer.verifyOnChatOpen(
        fake.client,
        at: at.add(const Duration(minutes: 9, seconds: 59)),
      );
      expect(store.choices['agent-a']!.verificationReason, 'no_credit');
      await writer.verifyOnChatOpen(
        fake.client,
        at: at.add(const Duration(minutes: 10)),
      );
      expect(
        store.choices['agent-a']!.deliveryState,
        ModelAccessState.verified,
      );
      expect(store.choices['agent-b']!.verificationReason, 'no_credit');
      expect(
        fake.calls.where((c) => c.body['command'] == 'verify'),
        hasLength(2),
      );
      await writer.verifyOnChatOpen(
        fake.client,
        at: at.add(const Duration(minutes: 20)),
      );
      expect(
        fake.calls.where((c) => c.body['command'] == 'verify'),
        hasLength(2),
      );
    },
  );

  test('a route change during verification cannot clear the warning', () async {
    final store = MemoryModelStore()
      ..choices['agent-a'] = warningAt(DateTime.utc(2026));
    final fake = FakeModelCredentials();
    final client = HermesAgentCredentialsClient(
      request: (body, {requestId}) async {
        final result = await fake.request(body, requestId: requestId);
        if (body['command'] == 'verify') fake.credentialRevision = '22' * 32;
        return result;
      },
      readOpenRouterKey: () async => null,
      requireCurrent: () {},
      encryptedConnectorAvailable: () => true,
    );
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final writer = ModelAccessEvidenceWriter(
      store: store,
      storageId: 'agent-a',
      requireCurrent: () {},
      onChanged: () {},
    );
    await writer.verifyOnChatOpen(client);
    expect(store.choices['agent-a']!.verificationReason, 'no_credit');
    expect(logs.join(), contains('operation=model_evidence_revision_changed'));
  });

  for (final diagnostic in {
    AgentCredentialsFailure.timedOut: ('timed_out', 'provider_timeout'),
    AgentCredentialsFailure.unreachable: (
      'degraded',
      'agent_credentials_unreachable',
    ),
    AgentCredentialsFailure.keyRejected: (
      'failed',
      'provider_authentication_failed',
    ),
    AgentCredentialsFailure.cancelled: ('cancelled', 'provider_cancelled'),
  }.entries) {
    test(
      'reverify ${diagnostic.key} retains its exact diagnosis once',
      () async {
        final store = MemoryModelStore()
          ..choices['agent-a'] = warningAt(DateTime.utc(2026));
        final fake = FakeModelCredentials()..failure = diagnostic.key;
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final writer = ModelAccessEvidenceWriter(
          store: store,
          storageId: 'agent-a',
          requireCurrent: () {},
          onChanged: () {},
        );
        final at = DateTime.utc(2026);
        await expectLater(
          writer.verifyOnChatOpen(fake.client, at: at),
          throwsA(isA<AgentCredentialsException>()),
        );
        await writer.verifyOnChatOpen(fake.client, at: at);
        expect(fake.calls, hasLength(1));
        expect(store.choices['agent-a']!.verificationReason, 'no_credit');
        final terminal = logs.where(
          (line) =>
              line.contains('operation=model_evidence_verify ') &&
              !line.contains('event=api.agent_credentials.started'),
        );
        expect(terminal, hasLength(1));
        expect(
          terminal.single,
          allOf(
            contains('event=api.agent_credentials.${diagnostic.value.$1}'),
            contains('errorCode=${diagnostic.value.$2}'),
            contains('errorRuntimeType='),
          ),
        );
        expect(logs.join(), isNot(contains('operation=model_evidence_queue')));
      },
    );
  }

  test(
    'a correction queued during the probe wins over its older result',
    () async {
      final store = MemoryModelStore()
        ..choices['agent-a'] = warningAt(DateTime.utc(2026));
      final fake = FakeModelCredentials();
      final gate = Completer<void>();
      final entered = Completer<void>();
      final client = HermesAgentCredentialsClient(
        request: (body, {requestId}) async {
          if (body['command'] == 'verify') {
            entered.complete();
            await gate.future;
          }
          return fake.request(body, requestId: requestId);
        },
        readOpenRouterKey: () async => null,
        requireCurrent: () {},
        encryptedConnectorAvailable: () => true,
      );
      final writer = ModelAccessEvidenceWriter(
        store: store,
        storageId: 'agent-a',
        requireCurrent: () {},
        onChanged: () {},
      );
      final verifying = writer.verifyOnChatOpen(client);
      await entered.future;
      final correction = warningAt(DateTime.utc(2027));
      final saving = writer.save(correction);
      gate.complete();
      await Future.wait([verifying, saving]);
      expect(store.choices['agent-a'], correction);
    },
  );

  test(
    'storage failure is logged and the next correction can persist',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final store = MemoryModelStore()..failChoiceSaveOnce = true;
      final writer = ModelAccessEvidenceWriter(
        store: store,
        storageId: 'agent-a',
        requireCurrent: () {},
        onChanged: () {},
      );
      final choice = warningAt(DateTime.utc(2026));
      await expectLater(writer.save(choice), throwsStateError);
      expect(logs.join(), contains('api.agent_credentials.failed'));
      expect(logs.join(), contains('operation=model_evidence_save'));
      expect(logs.join(), contains('errorCode='));
      await writer.save(choice);
      expect(store.choices['agent-a'], choice);
    },
  );

  test('ten-minute admission survives reopening the evidence owner', () async {
    final store = MemoryModelStore()
      ..choices['agent-a'] = warningAt(DateTime.utc(2026));
    final fake = FakeModelCredentials()
      ..verificationState = AgentVerificationState.noCredit;
    ModelAccessEvidenceWriter writer() => ModelAccessEvidenceWriter(
      store: store,
      storageId: 'agent-a',
      requireCurrent: () {},
      onChanged: () {},
    );
    final at = DateTime.utc(2026);
    await writer().verifyOnChatOpen(fake.client, at: at);
    final roundtrip = ModelAccessChoice.fromJson(
      store.choices['agent-a']!.toJson(),
    );
    store.choices['agent-a'] = roundtrip;
    await writer().verifyOnChatOpen(
      fake.client,
      at: at.add(const Duration(minutes: 1)),
    );
    expect(
      fake.calls.where((c) => c.body['command'] == 'verify'),
      hasLength(1),
    );
  });

  test('retired evidence owner cannot write into a new account', () async {
    final store = MemoryModelStore();
    final writer = ModelAccessEvidenceWriter(
      store: store,
      storageId: 'agent-a',
      requireCurrent: () => throw StateError('retired'),
      onChanged: () => fail('must not publish'),
    );
    await expectLater(
      writer.save(warningAt(DateTime.utc(2026))),
      throwsStateError,
    );
    expect(store.choices, isEmpty);
  });
}

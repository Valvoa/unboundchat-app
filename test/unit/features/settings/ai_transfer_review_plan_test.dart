// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/providers/ai_transfer_review_provider.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_provider.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';

class _Persistence implements AiTransferConsentPersistence {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

class _Identity extends LocalDataIdentityNotifier {
  void switchTo(LocalDataIdentity identity) => state = identity;
}

void main() {
  test(
    'self-hosted helper review keeps colons in endpoint and model ids',
    () async {
      // The old modelId.indexOf(':') lookup requested "http", not this endpoint.
      const endpointId = 'http:localhost:11434';
      const modelId = 'llama3:8b';
      final service = AiTransferConsentService(
        identity: const LocalDataIdentity.guest(),
        store: AiTransferConsentStore(_Persistence()),
        identityIsCurrent: () => true,
      )..configure('apple-ai-sharing-v2');
      final client = SelfHostedService(
        baseUrl: 'http://localhost:11434/v1',
        endpointId: endpointId,
        routingRevision: 'fixture-revision',
        consentAdmission: AiTransferClientAdmission(
          service: service,
          authorityIsCurrent: () async => true,
        ),
      );
      final requestedEndpoints = <String>[];
      final container = ProviderContainer(
        overrides: [
          aiTransferConsentApplePlatformProvider.overrideWithValue(true),
          selfHostedServiceProvider.overrideWith((ref, requestedId) async {
            requestedEndpoints.add(requestedId);
            return requestedId == endpointId ? client : null;
          }),
        ],
      );
      addTearDown(container.dispose);
      final plan = await prepareAiTransferReview(container, [
        const AiTransferReviewRequest(
          modelKey: 'selfHosted:$endpointId/$modelId',
          purpose: AiTransferPurpose.title,
          data: {AiTransferData.text},
        ),
      ], callerIsCurrent: () => true);
      expect(requestedEndpoints, [endpointId]);
      expect(plan!.entries, hasLength(1));
      final entry = plan.entries.single;
      final expectedScope = client.transferRoute.scope(
        AiTransferPurpose.title,
        {AiTransferData.text},
      );
      expect(entry.scope.fingerprint, expectedScope.fingerprint);
      expect(entry.admission, same(client.consentAdmission));
      expect(await service.savedScopes(), isEmpty);
      expect(await plan.approve(), isTrue);
      expect(
        (await service.savedScopes()).single.fingerprint,
        expectedScope.fingerprint,
      );
    },
  );

  test('delayed preflight cannot revive an A-to-B-to-A operation', () async {
    final store = AiTransferConsentStore(_Persistence());
    final ready = Completer<void>();
    final release = Completer<OpenAIService>();
    final container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(_Identity.new),
        aiTransferConsentApplePlatformProvider.overrideWithValue(true),
        aiTransferConsentServiceProvider.overrideWith((ref) {
          final identity = ref.watch(localDataIdentityProvider);
          final service = AiTransferConsentService(
            identity: identity,
            store: store,
            identityIsCurrent: () =>
                ref.mounted && ref.read(localDataIdentityProvider) == identity,
          )..configure('apple-ai-sharing-v2');
          ref.onDispose(service.close);
          return service;
        }),
        asyncOpenAIServiceProvider.overrideWith((_) async {
          ready.complete();
          return release.future;
        }),
      ],
    );
    addTearDown(container.dispose);
    final first = container.read(aiTransferConsentServiceProvider)!;
    final operation = tryCaptureAiTransferOperation(
      container,
      expectedIdentity: const LocalDataIdentity.guest(),
    );
    final pending = prepareAiTransferReview(
      container,
      [
        const AiTransferReviewRequest(
          modelKey: 'openAi:fixture',
          purpose: AiTransferPurpose.chat,
          data: {AiTransferData.text},
        ),
      ],
      callerIsCurrent: () => isAiTransferOperationCurrent(container, operation),
    );
    final refused = expectLater(pending, throwsStateError);
    await ready.future;
    final identity =
        container.read(localDataIdentityProvider.notifier) as _Identity;
    identity.switchTo(LocalDataIdentity.authenticated('synthetic-b'));
    container.read(aiTransferConsentServiceProvider);
    identity.switchTo(const LocalDataIdentity.guest());
    container.read(aiTransferConsentServiceProvider);
    release.complete(
      OpenAIService(
        apiKey: 'synthetic',
        consentAdmission: AiTransferClientAdmission(
          service: first,
          authorityIsCurrent: () async => true,
        ),
      ),
    );
    await refused;
    expect(isAiTransferOperationCurrent(container, operation), isFalse);
    expect(
      await container.read(aiTransferConsentServiceProvider)!.savedScopes(),
      isEmpty,
    );
  });

  test(
    'unavailable optional title does not block required chat review',
    () async {
      final service = AiTransferConsentService(
        identity: const LocalDataIdentity.guest(),
        store: AiTransferConsentStore(_Persistence()),
        identityIsCurrent: () => true,
      )..configure('apple-ai-sharing-v2');
      final client = OpenAIService(
        apiKey: 'synthetic',
        consentAdmission: AiTransferClientAdmission(
          service: service,
          authorityIsCurrent: () async => true,
        ),
      );
      final container = ProviderContainer(
        overrides: [
          aiTransferConsentApplePlatformProvider.overrideWithValue(true),
          asyncOpenAIServiceProvider.overrideWith((_) async => client),
          asyncOpenRouterServiceProvider.overrideWith((_) async => null),
        ],
      );
      addTearDown(container.dispose);
      const chat = AiTransferReviewRequest(
        modelKey: 'openAi:fixture',
        purpose: AiTransferPurpose.chat,
        data: {AiTransferData.text},
      );
      const title = AiTransferReviewRequest(
        modelKey: 'openRouter:unavailable',
        purpose: AiTransferPurpose.title,
        data: {AiTransferData.text},
        optional: true,
      );
      final plan = await prepareAiTransferReview(container, [
        chat,
        title,
      ], callerIsCurrent: () => true);
      expect(plan!.entries, hasLength(1));
      expect(plan.entries.single.scope.purpose, AiTransferPurpose.chat);
      expect(await plan.approve(), isTrue);
      expect((await service.savedScopes()).map((scope) => scope.purpose), [
        AiTransferPurpose.chat,
      ]);
      await expectLater(
        prepareAiTransferReview(container, [
          const AiTransferReviewRequest(
            modelKey: 'openRouter:unavailable',
            purpose: AiTransferPurpose.transcription,
            data: {AiTransferData.audio},
          ),
        ], callerIsCurrent: () => true),
        throwsStateError,
      );
    },
  );

  test(
    'old revoke session cannot mutate a replacement account service',
    () async {
      final store = AiTransferConsentStore(_Persistence());
      AiTransferConsentService makeService() => AiTransferConsentService(
        identity: const LocalDataIdentity.guest(),
        store: store,
        identityIsCurrent: () => true,
      )..configure('apple-ai-sharing-v2');
      final first = makeService();
      final second = makeService();
      final scope = directAiTransferRoute(
        id: 'fixture',
        name: 'Fixture',
        baseUrl: 'https://fixture.invalid',
      ).scope(AiTransferPurpose.chat, {AiTransferData.text});
      await first.approve(first.beginReview(scope));
      var active = first;
      final container = ProviderContainer(
        overrides: [
          aiTransferConsentServiceProvider.overrideWith((_) => active),
        ],
      );
      addTearDown(container.dispose);
      final session = AiTransferPermissionSession(container);
      active = second;
      container.invalidate(aiTransferConsentServiceProvider);
      expect(session.isCurrent, isFalse);
      await expectLater(session.revoke(scope: scope), throwsStateError);
      expect(await second.allowsTransfer(scope), isTrue);
    },
  );
}

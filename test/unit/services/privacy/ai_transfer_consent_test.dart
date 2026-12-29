// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';
import '../../../helpers/service_failure_logs.dart';

void main() {
  final account = LocalDataIdentity.authenticated('synthetic-account-a');
  final other = LocalDataIdentity.authenticated('synthetic-account-b');
  late _Persistence persistence;
  late AiTransferConsentStore store;
  late AiTransferConsentService service;
  late bool current;
  AiTransferConsentService make(LocalDataIdentity identity) =>
      AiTransferConsentService(
        identity: identity,
        store: store,
        identityIsCurrent: () => current,
      )..configure('config-1');
  setUp(() {
    current = true;
    persistence = _Persistence();
    store = AiTransferConsentStore(persistence);
    service = make(account);
  });

  test('cannot mint a new retired Hermes consent scope', () async {
    final scope = _scope(destination: 'hermes:retired');
    expect(await store.grant(account, scope, () => true), isFalse);
    expect(persistence.values, isEmpty);
    expect(store.available(account), isTrue);
  });

  test('drops only legacy Hermes scopes and keeps ordinary consent', () async {
    final ordinary = _scope();
    final retired = _scope(destination: 'hermes:old-gateway');
    final key = 'account.${account.namespace}';
    persistence.values[key] = jsonEncode({
      'version': 3,
      'grants': [
        {'scope': ordinary.toJson(), 'instanceId': 'a' * 64},
        {'scope': retired.toJson(), 'instanceId': 'b' * 64},
      ],
    });
    expect((await store.list(account)).map((scope) => scope.fingerprint), [
      ordinary.fingerprint,
    ]);
    expect(await store.contains(account, ordinary.fingerprint), isTrue);
    expect(
      await store.grantInstanceId(account, ordinary.fingerprint),
      'a' * 64,
    );
    expect(await store.contains(account, retired.fingerprint), isFalse);
    final saved = jsonDecode(persistence.values[key]!) as Map;
    expect(saved['grants'], [
      {'scope': ordinary.toJson(), 'instanceId': 'a' * 64},
    ]);
  });

  test(
    'reviewed category superset admits subsets but not inverse/purpose/route',
    () async {
      final grant = _scope(
        data: {AiTransferData.text, AiTransferData.image},
        routing: 'route-a',
      );
      await service.approve(service.beginReview(grant));
      expect(await service.allowsTransfer(_scope(routing: 'route-a')), isTrue);
      expect(
        await service.allowsTransfer(
          _scope(routing: 'route-a', data: {AiTransferData.audio}),
        ),
        isFalse,
      );
      expect(
        await service.allowsTransfer(
          _scope(routing: 'route-a', purpose: AiTransferPurpose.agent),
        ),
        isFalse,
      );
      expect(await service.allowsTransfer(_scope(routing: 'route-b')), isFalse);
      expect(
        await service.allowsTransfer(
          _scope(routing: 'route-a', destination: 'other'),
        ),
        isFalse,
      );
      await service.revoke(scope: grant);
      expect(await service.allowsTransfer(_scope(routing: 'route-a')), isFalse);
    },
  );

  test(
    'live invalidation rejects tickets and permits without revoking same recipient',
    () async {
      final grant = _scope(routing: 'route-a');
      await service.approve(service.beginReview(grant));
      final review = service.beginReview(grant);
      final permit = (await service.admissionPermit(grant))!;
      service.invalidatePendingReviews();
      expect(service.isPermitCurrent(permit), isFalse);
      expect(await service.approve(review), isFalse);
      expect(await service.allowsTransfer(grant), isTrue);
    },
  );

  test('legacy scopes cannot authorize named routed transfers', () async {
    final old = _scope().toJson()
      ..remove('routing')
      ..remove('recipients');
    final legacy = AiTransferConsentScope.fromJson(old);
    await service.approve(service.beginReview(legacy));
    expect(
      await service.allowsTransfer(
        _scope(
          routing: 'actual-route',
          recipients: [AiTransferRecipient(id: 'openai', name: 'OpenAI')],
        ),
      ),
      isFalse,
    );
  });

  test(
    'realistic registry sets across all purposes fit bounded metadata',
    () async {
      final recipients = List.generate(
        160,
        (i) => AiTransferRecipient(
          id: 'openrouter:provider-$i',
          name: 'Synthetic Provider $i',
        ),
      );
      for (final purpose in AiTransferPurpose.values) {
        final grant = _scope(
          purpose: purpose,
          recipients: recipients,
          routing: 'registry',
        );
        expect(await service.approve(service.beginReview(grant)), isTrue);
        expect(await service.allowsTransfer(grant), isTrue);
      }
      expect(persistence.values.values.single.length, lessThan(262144));
      expect(
        await service.allowsTransfer(
          _scope(
            routing: 'registry',
            recipients: [
              ...recipients,
              AiTransferRecipient(id: 'new-provider', name: 'New provider'),
            ],
          ),
        ),
        isFalse,
      );
    },
  );

  test('approval instance survives restart and repeat review', () async {
    final scope = _scope(routing: 'hermes-policy-1');
    expect(
      await service.grantInstanceId(scope, service.beginOperation()),
      isNull,
    );
    expect(await service.approve(service.beginReview(scope)), isTrue);
    final instanceId = await service.grantInstanceId(
      scope,
      service.beginOperation(),
    );
    expect(instanceId, matches(RegExp(r'^[a-f0-9]{64}$')));
    expect(await service.approve(service.beginReview(scope)), isTrue);
    expect(
      await service.grantInstanceId(scope, service.beginOperation()),
      instanceId,
    );
    store = AiTransferConsentStore(persistence);
    service = make(account);
    expect(
      await service.grantInstanceId(scope, service.beginOperation()),
      instanceId,
    );
    final record =
        jsonDecode(persistence.values.values.single) as Map<String, dynamic>;
    expect(record['version'], 3);
    expect((record['grants'] as List).single['instanceId'], instanceId);
  });

  test(
    'revoke and renewed approval cannot revive original queued instance',
    () async {
      final scope = _scope(routing: 'hermes-policy-1');
      await service.approve(service.beginReview(scope));
      final originalOperation = service.beginOperation();
      final original = await service.grantInstanceId(scope, originalOperation);
      await service.revoke(scope: scope);
      expect(await service.grantInstanceId(scope, originalOperation), isNull);
      await service.approve(service.beginReview(scope));
      final renewed = await service.grantInstanceId(
        scope,
        service.beginOperation(),
      );
      expect(renewed, isNotNull);
      expect(renewed, isNot(original));
      expect(await service.grantInstanceId(scope, originalOperation), isNull);
      store = AiTransferConsentStore(persistence);
      service = make(account);
      expect(
        await service.grantInstanceId(scope, service.beginOperation()),
        renewed,
      );
      expect(await service.grantInstanceId(scope, originalOperation), isNull);
    },
  );

  for (final version in [1, 2]) {
    test(
      'legacy v$version grant remains ordinary permission until current review',
      () async {
        final scope = _scope(routing: 'legacy-route');
        persistence.values['account.${account.namespace}'] = jsonEncode({
          'version': version,
          'grants': [scope.toJson()],
        });
        expect(await service.allowsTransfer(scope), isTrue);
        expect(
          await service.grantInstanceId(scope, service.beginOperation()),
          isNull,
        );
        // An unrelated grant may migrate the existing record format, but cannot
        // silently manufacture recipient permission for a queued Hermes send.
        final otherScope = _scope(destination: 'other', routing: 'other-route');
        await service.approve(service.beginReview(otherScope));
        expect(await service.allowsTransfer(scope), isTrue);
        expect(
          await service.grantInstanceId(scope, service.beginOperation()),
          isNull,
        );
        await service.approve(service.beginReview(scope));
        expect(
          await service.grantInstanceId(scope, service.beginOperation()),
          isNotNull,
        );
      },
    );
  }

  test('grant instance readback mismatch never authorizes content', () async {
    persistence.corruptGrantInstance = true;
    final scope = _scope(routing: 'hermes-policy-1');
    final operation = service.beginOperation();
    await expectLater(
      service.approve(service.beginReview(scope)),
      throwsA(isA<AiTransferConsentIndeterminate>()),
    );
    expect(await service.grantInstanceId(scope, operation), isNull);
    expect(() => service.beginOperation(), throwsStateError);
    expect(await service.allowsTransfer(scope), isFalse);
  });

  test('new, missing, and unconfigured grants deny', () async {
    expect(await service.isAllowed(_scope()), isFalse);
    final fresh = AiTransferConsentService(
      identity: account,
      store: store,
      identityIsCurrent: () => true,
    );
    expect(await fresh.isAllowed(_scope()), isFalse);
    expect(() => fresh.beginReview(_scope()), throwsStateError);
  });

  test('grant stays loading until write and readback settle', () async {
    persistence.writeBarrier = Completer<void>();
    final saving = service.approve(service.beginReview(_scope()));
    await persistence.writeStarted.future;
    expect(service.status, AiTransferConsentStatus.loading);
    persistence.writeBarrier!.complete();
    expect(await saving, isTrue);
    expect(await service.isAllowed(_scope()), isTrue);
    final raw = persistence.values.values.single;
    expect(raw, isNot(contains('synthetic-account')));
    expect(raw, contains('openai'));
    expect(
      (await service.savedScopes()).single.fingerprint,
      _scope().fingerprint,
    );
  });

  test(
    'grant survives new store/service but not account or Guest switch',
    () async {
      await service.approve(service.beginReview(_scope()));
      store = AiTransferConsentStore(persistence);
      expect(await make(account).isAllowed(_scope()), isTrue);
      expect(await make(other).isAllowed(_scope()), isFalse);
      expect(
        await make(const LocalDataIdentity.guest()).isAllowed(_scope()),
        isFalse,
      );
    },
  );

  test(
    'every scope dimension must match, including exact category set',
    () async {
      await service.approve(service.beginReview(_scope()));
      for (final changed in [
        _scope(destination: 'google'),
        _scope(purpose: AiTransferPurpose.agent),
        _scope(data: {AiTransferData.text, AiTransferData.image}),
        _scope(data: {AiTransferData.image}),
        _scope(revision: 2),
        _scope(configuration: 'config-2'),
      ]) {
        expect(await service.isAllowed(changed), isFalse);
      }
    },
  );

  test('immutable categories canonicalize order', () {
    final data = {AiTransferData.text, AiTransferData.image};
    final scope = _scope(data: data);
    data.clear();
    expect(
      scope.fingerprint,
      _scope(data: {AiTransferData.image, AiTransferData.text}).fingerprint,
    );
    expect(() => scope.data.clear(), throwsUnsupportedError);
  });

  test('foreign and consumed review tickets cannot approve', () async {
    final review = service.beginReview(_scope());
    expect(await make(account).approve(review), isFalse);
    expect(await service.approve(review), isTrue);
    expect(await service.approve(review), isFalse);
  });

  test('configuration A to B to A invalidates outstanding reviews', () async {
    final review = service.beginReview(_scope());
    service.configure('config-2');
    service.configure('config-1');
    expect(await service.approve(review), isFalse);
    expect(persistence.values, isEmpty);
  });

  test('identity loss or disposal during save removes stale grant', () async {
    for (final dispose in [false, true]) {
      persistence = _Persistence();
      store = AiTransferConsentStore(persistence);
      current = true;
      service = make(account);
      persistence.writeBarrier = Completer<void>();
      final saving = service.approve(service.beginReview(_scope()));
      await persistence.writeStarted.future;
      if (dispose) {
        service.close();
      } else {
        current = false;
      }
      persistence.writeBarrier!.complete();
      expect(await saving, isFalse);
      expect(persistence.values, isEmpty);
    }
  });

  test('revoke during pending save wins and survives restart', () async {
    persistence.writeBarrier = Completer<void>();
    final saving = service.approve(service.beginReview(_scope()));
    await persistence.writeStarted.future;
    final revoking = service.revoke();
    persistence.writeBarrier!.complete();
    expect(await saving, isFalse);
    await revoking;
    expect(await make(account).isAllowed(_scope()), isFalse);
  });

  test(
    'revocation invalidates earlier review and preserves other scope',
    () async {
      final audio = _scope(purpose: AiTransferPurpose.transcription);
      await service.approve(service.beginReview(_scope()));
      await service.approve(service.beginReview(audio));
      final stale = service.beginReview(_scope());
      await service.revoke(scope: _scope());
      expect(await service.approve(stale), isFalse);
      expect(await service.isAllowed(_scope()), isFalse);
      expect(await service.isAllowed(audio), isTrue);
    },
  );

  test('concurrent services serialize updates without losing grants', () async {
    final second = make(account);
    final audio = _scope(purpose: AiTransferPurpose.transcription);
    expect(
      await Future.wait([
        service.approve(service.beginReview(_scope())),
        second.approve(second.beginReview(audio)),
      ]),
      [true, true],
    );
    expect(await service.isAllowed(_scope()), isTrue);
    expect(await service.isAllowed(audio), isTrue);
  });

  test(
    'read failure denies and reports failure without poisoning other account',
    () async {
      persistence.failRead = true;
      await expectLater(
        service.isAllowed(_scope()),
        throwsA(isA<AiTransferConsentIndeterminate>()),
      );
      expect(service.status, AiTransferConsentStatus.failed);
      persistence.failRead = false;
      expect(await service.isAllowed(_scope()), isFalse);
      final second = make(other);
      expect(await second.approve(second.beginReview(_scope())), isTrue);
    },
  );

  test('write failure and silent write loss never authorize', () async {
    for (final throwing in [true, false]) {
      persistence = _Persistence()
        ..failWrite = throwing
        ..dropWrite = !throwing;
      store = AiTransferConsentStore(persistence);
      service = make(account);
      await expectLater(
        service.approve(service.beginReview(_scope())),
        throwsA(isA<AiTransferConsentIndeterminate>()),
      );
      expect(service.status, AiTransferConsentStatus.failed);
      expect(await service.isAllowed(_scope()), isFalse);
    }
  });

  test(
    'recipient count and duplicate identities reject instead of truncating',
    () {
      final recipient = AiTransferRecipient(id: 'host', name: 'Host');
      expect(
        () => _scope(recipients: [recipient, recipient]),
        throwsArgumentError,
      );
      expect(
        () => _scope(
          recipients: List.generate(
            513,
            (i) => AiTransferRecipient(id: 'host-$i', name: 'Host $i'),
          ),
        ),
        throwsArgumentError,
      );
    },
  );

  test(
    'UTF-8 capacity rejects oversized metadata before persistence',
    () async {
      final recipients = List.generate(
        512,
        (i) => AiTransferRecipient(
          id: 'host-$i',
          name: List.filled(200, '界').join(),
        ),
      );
      await expectLater(
        service.approve(
          service.beginReview(
            _scope(recipients: recipients, routing: 'large-registry'),
          ),
        ),
        throwsA(isA<AiTransferConsentIndeterminate>()),
      );
      expect(persistence.values, isEmpty);
      final oversized = jsonEncode({
        'version': 2,
        'grants': [
          _scope(recipients: recipients, routing: 'large-registry').toJson(),
        ],
      });
      expect(oversized.length, lessThan(262144));
      expect(utf8.encode(oversized).length, greaterThan(262144));
      final loadedStore = AiTransferConsentStore(
        _Persistence()..values['account.${account.namespace}'] = oversized,
      );
      await expectLater(
        loadedStore.list(account),
        throwsA(isA<AiTransferConsentIndeterminate>()),
      );
    },
  );

  test('malformed and unknown-version records fail closed', () async {
    for (final raw in [
      '{',
      '{}',
      '{"version":4,"grants":[]}',
      '{"version":1,"grants":["not-a-fingerprint"]}',
    ]) {
      persistence = _Persistence()
        ..values['account.${account.namespace}'] = raw;
      store = AiTransferConsentStore(persistence);
      service = make(account);
      await expectLater(
        service.isAllowed(_scope()),
        throwsA(isA<AiTransferConsentIndeterminate>()),
      );
      expect(await service.isAllowed(_scope()), isFalse);
    }
  });

  test(
    'account erase removes only its grants, including pending writers',
    () async {
      final second = make(other);
      final guest = make(const LocalDataIdentity.guest());
      await second.approve(second.beginReview(_scope()));
      await guest.approve(guest.beginReview(_scope()));
      persistence.writeBarrier = Completer<void>();
      persistence.writeStarted = Completer<void>();
      final saving = service.approve(service.beginReview(_scope()));
      await persistence.writeStarted.future;
      final erasing = store.eraseAccount(account);
      persistence.writeBarrier!.complete();
      expect(await saving, isFalse);
      await erasing;
      expect(await service.isAllowed(_scope()), isFalse);
      expect(await second.isAllowed(_scope()), isTrue);
      expect(await guest.isAllowed(_scope()), isTrue);
      expect(
        persistence.values.keys,
        isNot(contains('account.${account.namespace}')),
      );
    },
  );

  test(
    'erase failure propagates and fences permission, retry verifies deletion',
    () async {
      await service.approve(service.beginReview(_scope()));
      persistence.dropDelete = true;
      await expectLater(
        store.eraseAccount(account),
        throwsA(isA<AiTransferConsentIndeterminate>()),
      );
      expect(await service.isAllowed(_scope()), isFalse);
      persistence.dropDelete = false;
      await store.eraseAccount(account);
      expect(persistence.values, isEmpty);
    },
  );

  test(
    'revoke storage error reports failure; successful retry recovers',
    () async {
      final failureLogs = captureServiceFailureLogs();

      await service.approve(service.beginReview(_scope()));
      persistence.failDelete = true;
      await expectLater(
        service.revoke(),
        throwsA(isA<AiTransferConsentIndeterminate>()),
      );
      expect(await service.isAllowed(_scope()), isFalse);
      persistence.failDelete = false;
      await service.revoke();
      expect(await service.isAllowed(_scope()), isFalse);

      await Future<void>.delayed(Duration.zero);
      expectServiceFailureLog(
        failureLogs,
        event: 'storage.policy_mutation.degraded',
        source: 'ai_transfer_consent_store',
      );
    },
  );

  test(
    'lost write reply is indeterminate, restart reconciles durable approved grant',
    () async {
      persistence.failAfterWrite = true;
      await expectLater(
        service.approve(service.beginReview(_scope())),
        throwsA(isA<AiTransferConsentIndeterminate>()),
      );
      expect(await service.isAllowed(_scope()), isFalse);
      persistence.failAfterWrite = false;
      store = AiTransferConsentStore(persistence);
      expect(await make(account).isAllowed(_scope()), isTrue);
    },
  );

  test(
    'deadline retains serialization until native write settles, revoke wins',
    () async {
      store = AiTransferConsentStore(
        persistence,
        deadline: const Duration(milliseconds: 25),
      );
      service = make(account);
      persistence.writeBarrier = Completer<void>();
      final saving = service.approve(service.beginReview(_scope()));
      await persistence.writeStarted.future;
      await expectLater(saving, throwsA(isA<AiTransferConsentIndeterminate>()));
      final revoking = service.revoke();
      expect(persistence.values, isEmpty);
      persistence.writeBarrier!.complete();
      await revoking;
      store = AiTransferConsentStore(persistence);
      expect(await make(account).isAllowed(_scope()), isFalse);
    },
  );

  test(
    'removed configuration metadata stays inspectable and individually revocable',
    () async {
      final original = _scope();
      await service.approve(service.beginReview(original));
      service.configure('config-2');
      final saved = await service.savedScopes();
      expect(saved.single.destination, original.destination);
      expect(saved.single.purpose, original.purpose);
      await service.revoke(scope: saved.single);
      expect(await service.savedScopes(), isEmpty);
    },
  );

  test('rejected inputs never accept empty scope or configuration', () {
    expect(() => _scope(data: {}), throwsArgumentError);
    expect(() => _scope(revision: 0), throwsArgumentError);
    expect(() => _scope(destination: ''), throwsArgumentError);
    expect(() => service.configure(''), throwsArgumentError);
  });
}

AiTransferConsentScope _scope({
  String destination = 'openai',
  AiTransferPurpose purpose = AiTransferPurpose.chat,
  Set<AiTransferData> data = const {AiTransferData.text},
  int revision = 1,
  String configuration = 'config-1',
  String routing = '',
  List<AiTransferRecipient> recipients = const [],
}) => AiTransferConsentScope(
  destination: destination,
  purpose: purpose,
  data: data,
  disclosureRevision: revision,
  configurationGeneration: configuration,
  routingContext: routing,
  recipients: recipients,
);

class _Persistence implements AiTransferConsentPersistence {
  final values = <String, String>{};
  bool failRead = false, failWrite = false, dropWrite = false;
  bool failAfterWrite = false;
  bool corruptGrantInstance = false;
  bool failDelete = false, dropDelete = false;
  Completer<void>? writeBarrier;
  Completer<void> writeStarted = Completer<void>();
  @override
  Future<String?> read(String key) async {
    if (failRead) throw StateError('Synthetic read failure');
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (!writeStarted.isCompleted) writeStarted.complete();
    await writeBarrier?.future;
    if (failWrite) throw StateError('Synthetic write failure');
    if (!dropWrite) {
      if (corruptGrantInstance) {
        final record = jsonDecode(value) as Map<String, dynamic>;
        for (final grant in record['grants'] as List) {
          grant['instanceId'] = List.filled(64, '0').join();
        }
        values[key] = jsonEncode(record);
      } else {
        values[key] = value;
      }
    }
    if (failAfterWrite) throw StateError('Synthetic lost write reply');
    expect(jsonDecode(value), isA<Map<String, dynamic>>());
  }

  @override
  Future<void> delete(String key) async {
    if (failDelete) throw StateError('Synthetic delete failure');
    if (!dropDelete) values.remove(key);
  }
}

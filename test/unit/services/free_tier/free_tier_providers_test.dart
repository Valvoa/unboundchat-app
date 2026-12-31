// SPDX-License-Identifier: MIT
import '../../../helpers/test_provider_overrides.dart'
    show SettlementTimerProbe;
import '../../../helpers/free_tier_test_defaults.dart';
import '../../../helpers/deployment_fixtures.dart';

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/services/analytics/analytics_providers.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:uuid/uuid.dart';

class _FakeAdmissionStorage implements FreeTierAdmissionStorage {
  final values = <String, String>{};
  final deletedKeys = <String>[];
  Future<String?> Function(String key)? readOverride;
  Future<void> Function(String key, String? value)? writeOverride;

  @override
  Future<String?> read({required String key}) {
    final override = readOverride;
    if (override != null) return override(key);
    return Future.value(values[key]);
  }

  @override
  Future<void> write({required String key, required String? value}) async {
    final override = writeOverride;
    if (override != null) {
      await override(key, value);
      return;
    }
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }

  @override
  Future<void> delete({required String key}) async {
    deletedKeys.add(key);
    values.remove(key);
  }
}

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  tearDown(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    AppConfig.debugApplePureByokOverride = null;
  });

  group('free-tier decisions', () {
    for (final testCase
        in <
          ({
            bool hasKey,
            FreeTierStatus status,
            bool canSend,
            bool isFreeTierMode,
          })
        >[
          (
            hasKey: true,
            status: FreeTierStatus.unknown(),
            canSend: true,
            isFreeTierMode: false,
          ),
          (
            hasKey: false,
            status: FreeTierStatus.zero(),
            canSend: true,
            isFreeTierMode: true,
          ),
          (
            hasKey: false,
            status: FreeTierStatus.exhausted(),
            canSend: false,
            isFreeTierMode: false,
          ),
          (
            hasKey: false,
            status: const FreeTierStatus(
              messagesUsed: 0,
              costUsd: 0,
              isExhausted: false,
              available: false,
            ),
            canSend: false,
            isFreeTierMode: false,
          ),
          (
            hasKey: false,
            status: FreeTierStatus.unknown(),
            canSend: false,
            isFreeTierMode: false,
          ),
        ]) {
      test('hasKey=${testCase.hasKey}, availability='
          '${testCase.status.availability}', () async {
        final container = ProviderContainer(
          overrides: [
            ...noSavedFreeTierAgentOverrides(),
            hasAnyApiKeyProvider.overrideWith((_) async => testCase.hasKey),
            freeTierStatusProvider.overrideWith((_) async => testCase.status),
          ],
        );
        addTearDown(container.dispose);

        expect(
          await container.read(canSendMessagesProvider.future),
          testCase.canSend,
        );
        expect(
          await container.read(isFreeTierModeProvider.future),
          testCase.isFreeTierMode,
        );
        expect(
          await container.read(freeTierAvailabilityProvider.future),
          testCase.status.availability,
        );
      });
    }
  });

  group('freeTierQuotaPresentationProvider', () {
    ProviderContainer buildContainer(EntitlementDecision pro) {
      final container = ProviderContainer(
        overrides: [
          ...noSavedFreeTierAgentOverrides(),
          entitlementAccessProvider.overrideWithValue(
            EntitlementAccessState(pro: pro, sync: pro),
          ),
          hasAnyApiKeyProvider.overrideWith((_) async => false),
          freeTierStatusProvider.overrideWith(
            (_) async => FreeTierStatus.zero(),
          ),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    test('suppresses quota framing for granted Pro access', () async {
      final container = buildContainer(EntitlementDecision.granted);

      expect(
        await container.read(freeTierQuotaPresentationProvider.future),
        isFalse,
      );
    });

    test(
      'shows confirmed free quota while Pro verification is unknown',
      () async {
        final container = buildContainer(EntitlementDecision.unknown);

        expect(
          await container.read(freeTierQuotaPresentationProvider.future),
          isTrue,
        );
      },
    );

    test('shows quota framing for confirmed free access', () async {
      final container = buildContainer(EntitlementDecision.denied);

      expect(
        await container.read(freeTierQuotaPresentationProvider.future),
        isTrue,
      );
    });

    test('keeps free-tier routing enabled for granted keyless Pro', () async {
      final container = buildContainer(EntitlementDecision.granted);

      expect(await container.read(isFreeTierModeProvider.future), isTrue);
    });
  });

  group('freeTierDeviceIdProvider', () {
    test('reuses the analytics preference UUID', () async {
      const existingId = '550e8400-e29b-41d4-a716-446655440000';
      SharedPreferences.setMockInitialValues({
        'analytics_device_id': existingId,
      });
      final container = ProviderContainer(
        overrides: [
          analyticsServiceProvider.overrideWithValue(AnalyticsService()),
        ],
      );
      addTearDown(container.dispose);

      expect(await container.read(freeTierDeviceIdProvider.future), existingId);
    });

    test('replaces an invalid identity with a persisted UUID v4', () async {
      SharedPreferences.setMockInitialValues({
        'analytics_device_id': 'unknown-device',
      });
      final container = ProviderContainer(
        overrides: [
          analyticsServiceProvider.overrideWithValue(AnalyticsService()),
        ],
      );
      addTearDown(container.dispose);

      final deviceId = await container.read(freeTierDeviceIdProvider.future);
      final preferences = await SharedPreferences.getInstance();

      expect(Uuid.isValidUUID(fromString: deviceId), isTrue);
      expect(deviceId.split('-')[2].startsWith('4'), isTrue);
      expect(preferences.getString('analytics_device_id'), deviceId);
    });
  });

  group('freeTierAdmissionProvider', () {
    const deviceId = '550e8400-e29b-41d4-a716-446655440000';
    const nonce = '550e8400-e29b-41d4-a716-446655440000';
    final token = List.filled(43, 'A').join();
    late List<String> logLines;

    setUp(() {
      logLines = [];
      AppLogger.instance.installSessionSink(logLines.add);
    });

    tearDown(AppLogger.instance.clearSessionSink);

    ProviderContainer buildContainer({
      required FreeTierAdmissionStorage storage,
      required FreeTierAdmissionIssuer issuer,
      FreeTierAdmissionPolicy policy = const FreeTierAdmissionPolicy(
        storageTimeout: Duration(milliseconds: 20),
        networkTimeout: Duration(milliseconds: 50),
        providerTimeout: Duration(milliseconds: 100),
        retryAfter: Duration(hours: 1),
      ),
    }) {
      final container = ProviderContainer(
        overrides: [
          freeTierDeviceIdProvider.overrideWith((_) async => deviceId),
          freeTierAdmissionStorageProvider.overrideWithValue(storage),
          freeTierAdmissionIssuerProvider.overrideWithValue(issuer),
          freeTierAdmissionPolicyProvider.overrideWithValue(policy),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    List<String> admissionWarnings() => logLines
        .where(
          (line) => line.contains(
            'event=${LogEvents.authFreeTierAdmissionDegraded.id}',
          ),
        )
        .toList();

    List<String> admissionTimeouts() => logLines
        .where(
          (line) => line.contains(
            'event=${LogEvents.authFreeTierAdmissionTimedOut.id}',
          ),
        )
        .toList();

    test('internal profile skips storage, identity, and admission', () async {
      BackendBuildProfile.debugSelectedOverride = _internalProfile();
      AppConfig.debugApplePureByokOverride = false;
      var storageReads = 0;
      var identityReads = 0;
      var issuerCalls = 0;
      final storage = _FakeAdmissionStorage()
        ..readOverride = (_) async {
          storageReads++;
          return null;
        };
      final container = ProviderContainer(
        overrides: [
          freeTierDeviceIdProvider.overrideWith((_) async {
            identityReads++;
            return deviceId;
          }),
          freeTierAdmissionStorageProvider.overrideWithValue(storage),
          freeTierAdmissionIssuerProvider.overrideWithValue(({
            required deviceId,
            required nonce,
          }) async {
            issuerCalls++;
            return token;
          }),
        ],
      );
      addTearDown(container.dispose);

      expect(await container.read(freeTierAdmissionProvider.future), isNull);
      expect(await container.read(freeTierServiceProvider.future), isNull);
      expect(
        (await container.read(freeTierStatusProvider.future)).availability,
        FreeTierAvailability.unavailable,
      );
      expect(storageReads, 0);
      expect(identityReads, 0);
      expect(issuerCalls, 0);
    });

    test('storage read failure degrades without propagating', () async {
      final storage = _FakeAdmissionStorage()
        ..readOverride = (_) => Future.error(StateError('storage failed'));
      final container = buildContainer(
        storage: storage,
        issuer: ({required deviceId, required nonce}) async => token,
      );

      final result = await container.read(freeTierAdmissionProvider.future);

      expect(result, isNull);
      expect(admissionWarnings(), hasLength(1));
      expect(admissionWarnings().single, contains('stage=storage_read'));
    });

    testWidgets('a replaced admission read cannot retry after failure', (
      tester,
    ) async {
      await SettlementTimerProbe(tester.pump).run((clock) async {
        final pending = Completer<String?>();
        var reads = 0;
        final storage = _FakeAdmissionStorage()
          ..readOverride = (_) {
            reads++;
            return pending.future;
          };
        var issued = 0;
        final container = buildContainer(
          storage: storage,
          issuer: ({required deviceId, required nonce}) async {
            issued++;
            return token;
          },
        );
        final listener = container.listen(freeTierAdmissionProvider, (_, _) {});
        await tester.pump();
        expect(reads, 1);
        storage.readOverride = null;
        listener.pause();
        container.invalidate(freeTierAdmissionProvider);
        pending.completeError(StateError('late storage failure'));
        await tester.pump();
        expect(admissionWarnings(), hasLength(1));
        expect(clock.pendingTimers, isEmpty);
        listener.resume();
        expect(await container.read(freeTierAdmissionProvider.future), token);
        await tester.pump(const Duration(hours: 2));
        expect(container.read(freeTierAdmissionProvider).requireValue, token);
        expect(issued, 1);
        expect(tester.takeException(), isNull);
      });
    });

    test('hanging storage read times out and retries', () async {
      final never = Completer<String?>();
      final storage = _FakeAdmissionStorage()
        ..readOverride = (_) => never.future;
      var issuanceCalls = 0;
      final container = buildContainer(
        storage: storage,
        issuer: ({required deviceId, required nonce}) async {
          issuanceCalls++;
          return token;
        },
        policy: const FreeTierAdmissionPolicy(
          storageTimeout: Duration(milliseconds: 20),
          networkTimeout: Duration(milliseconds: 50),
          providerTimeout: Duration(milliseconds: 100),
          retryAfter: Duration(milliseconds: 10),
        ),
      );

      final result = await container.read(freeTierAdmissionProvider.future);

      expect(result, isNull);
      expect(issuanceCalls, 0);
      expect(admissionTimeouts(), hasLength(1));
      expect(admissionTimeouts().single, contains('stage=timeout'));
      expect(
        admissionTimeouts().single,
        contains('causeType=TimeoutException'),
      );
      expect(admissionWarnings(), isEmpty);

      storage.readOverride = null;
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(await container.read(freeTierAdmissionProvider.future), token);
      expect(issuanceCalls, 1);
      expect(admissionTimeouts(), hasLength(1));
      expect(admissionWarnings(), isEmpty);
    });

    test('network issuance failure degrades without propagating', () async {
      final storage = _FakeAdmissionStorage()
        ..values['unboundchat.free_tier.install_admission_nonce.v1'] = nonce;
      final container = buildContainer(
        storage: storage,
        issuer: ({required deviceId, required nonce}) => Future.error(
          DioException(requestOptions: RequestOptions(path: '/admission')),
        ),
      );

      final result = await container.read(freeTierAdmissionProvider.future);

      expect(result, isNull);
      expect(admissionWarnings(), hasLength(1));
      expect(admissionWarnings().single, contains('stage=network'));
    });

    DioException admissionHttpError(int statusCode) {
      final request = RequestOptions(path: '/admission');
      return DioException(
        requestOptions: request,
        type: DioExceptionType.badResponse,
        response: Response<void>(
          requestOptions: request,
          statusCode: statusCode,
        ),
      );
    }

    const shortRetryPolicy = FreeTierAdmissionPolicy(
      storageTimeout: Duration(milliseconds: 20),
      networkTimeout: Duration(milliseconds: 50),
      providerTimeout: Duration(milliseconds: 100),
      retryAfter: Duration(milliseconds: 10),
      refusalRetryAfter: Duration(milliseconds: 300),
    );

    test(
      'HTTP 429 refusal waits for the long retry and keeps the nonce',
      () async {
        final storage = _FakeAdmissionStorage()
          ..values['unboundchat.free_tier.install_admission_nonce.v1'] = nonce;
        var issuerCalls = 0;
        var refuse = true;
        final container = buildContainer(
          storage: storage,
          issuer: ({required deviceId, required nonce}) async {
            issuerCalls++;
            if (refuse) throw admissionHttpError(429);
            return token;
          },
          policy: shortRetryPolicy,
        );

        expect(await container.read(freeTierAdmissionProvider.future), isNull);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(await container.read(freeTierAdmissionProvider.future), isNull);

        expect(issuerCalls, 1);
        expect(admissionWarnings(), hasLength(1));
        expect(admissionWarnings().single, contains('stage=refused'));
        expect(container.read(freeTierAdmissionRefusedProvider), isTrue);
        expect(
          storage.values['unboundchat.free_tier.install_admission_nonce.v1'],
          nonce,
        );

        // No manual invalidate: only the armed refusal timer re-runs issuance.
        refuse = false;
        await Future<void>.delayed(const Duration(milliseconds: 400));

        expect(await container.read(freeTierAdmissionProvider.future), token);
        expect(issuerCalls, 2);
        expect(container.read(freeTierAdmissionRefusedProvider), isFalse);
      },
    );

    test('non-429 HTTP failure keeps the short retry', () async {
      final storage = _FakeAdmissionStorage()
        ..values['unboundchat.free_tier.install_admission_nonce.v1'] = nonce;
      var issuerCalls = 0;
      final container = buildContainer(
        storage: storage,
        issuer: ({required deviceId, required nonce}) async {
          issuerCalls++;
          if (issuerCalls == 1) throw admissionHttpError(503);
          return token;
        },
        policy: shortRetryPolicy,
      );

      expect(await container.read(freeTierAdmissionProvider.future), isNull);
      expect(admissionWarnings().single, contains('stage=network'));
      expect(container.read(freeTierAdmissionRefusedProvider), isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(await container.read(freeTierAdmissionProvider.future), token);
      expect(issuerCalls, 2);
    });

    test('storage write failure degrades without propagating', () async {
      final storage = _FakeAdmissionStorage()
        ..writeOverride = (_, _) =>
            Future.error(StateError('storage write failed'));
      final container = buildContainer(
        storage: storage,
        issuer: ({required deviceId, required nonce}) async => token,
      );

      final result = await container.read(freeTierAdmissionProvider.future);

      expect(result, isNull);
      expect(admissionWarnings(), hasLength(1));
      expect(admissionWarnings().single, contains('stage=storage_write'));
    });

    test('cached success returns the admission unchanged', () async {
      final storage = _FakeAdmissionStorage()
        ..values['unboundchat.free_tier.install_admission.v1'] = token
        ..values['unboundchat.free_tier.install_admission_device.v1'] =
            deviceId;
      var issuanceCalls = 0;
      final container = buildContainer(
        storage: storage,
        issuer: ({required deviceId, required nonce}) async {
          issuanceCalls++;
          return token;
        },
      );

      final result = await container.read(freeTierAdmissionProvider.future);

      expect(result, token);
      expect(issuanceCalls, 0);
      expect(admissionWarnings(), isEmpty);
    });

    test('issued success persists admission and clears nonce', () async {
      final storage = _FakeAdmissionStorage();
      final container = buildContainer(
        storage: storage,
        issuer: ({required deviceId, required nonce}) async => token,
      );

      final result = await container.read(freeTierAdmissionProvider.future);

      expect(result, token);
      expect(
        storage.values['unboundchat.free_tier.install_admission.v1'],
        token,
      );
      expect(
        storage.values['unboundchat.free_tier.install_admission_device.v1'],
        deviceId,
      );
      expect(
        storage.deletedKeys,
        contains('unboundchat.free_tier.install_admission_nonce.v1'),
      );
      expect(admissionWarnings(), isEmpty);
    });

    test('degraded result invalidates itself after the retry TTL', () async {
      var storageAvailable = false;
      final storage = _FakeAdmissionStorage()
        ..readOverride = (key) {
          if (!storageAvailable) {
            return Future.error(StateError('temporarily unavailable'));
          }
          return Future.value(
            key == 'unboundchat.free_tier.install_admission.v1'
                ? token
                : key == 'unboundchat.free_tier.install_admission_device.v1'
                ? deviceId
                : null,
          );
        };
      final container = buildContainer(
        storage: storage,
        issuer: ({required deviceId, required nonce}) async => token,
        policy: const FreeTierAdmissionPolicy(
          storageTimeout: Duration(milliseconds: 20),
          networkTimeout: Duration(milliseconds: 50),
          providerTimeout: Duration(milliseconds: 100),
          retryAfter: Duration(milliseconds: 10),
        ),
      );

      expect(await container.read(freeTierAdmissionProvider.future), isNull);
      storageAvailable = true;
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(await container.read(freeTierAdmissionProvider.future), token);
      expect(admissionWarnings(), hasLength(1));
    });

    test(
      'degraded admission produces unknown status and cannot send',
      () async {
        final container = ProviderContainer(
          overrides: [
            isOnlineProvider.overrideWithValue(true),
            hasAnyApiKeyProvider.overrideWith((_) async => false),
            freeTierDeviceIdProvider.overrideWith(
              (_) => Completer<String>().future,
            ),
            freeTierAdmissionProvider.overrideWith((_) async => null),
          ],
        );
        addTearDown(container.dispose);

        final status = await container.read(freeTierStatusProvider.future);

        expect(status.availability, FreeTierAvailability.unknown);
        expect(await container.read(canSendMessagesProvider.future), isFalse);
      },
    );
  });
}

const _profileFakeKey = 'synthetic-free-tier-provider-profile-key';

BackendBuildProfile _internalProfile() {
  return DeploymentFixtures.validateForTesting(
    values: <String, Object?>{
      BackendBuildProfileDefines.profile:
          BackendBuildProfile.internalStagingMarker,
      BackendBuildProfileDefines.hermesEnvironment: 'staging',
      BackendBuildProfileDefines.hermesRelayOrigin:
          DeploymentFixtures.internalStagingHermesRelayOrigin,
      BackendBuildProfileDefines.supabaseUrl:
          DeploymentFixtures.internalStagingSupabaseUrl,
      BackendBuildProfileDefines.supabasePublishableKey: _profileFakeKey,
      BackendBuildProfileDefines.firebaseProjectId:
          DeploymentFixtures.internalStagingFirebaseProjectId,
      BackendBuildProfileDefines.firebaseProjectNumber:
          DeploymentFixtures.internalStagingFirebaseProjectNumber,
      BackendBuildProfileDefines.firebaseAppId:
          DeploymentFixtures.internalStagingFirebaseAppId,
      BackendBuildProfileDefines.androidPackageName:
          DeploymentFixtures.internalStagingAndroidPackageName,
      BackendBuildProfileDefines.googleWebClientId:
          DeploymentFixtures.internalStagingGoogleWebClientId,
      BackendBuildProfileDefines.revenueCatEnabled: false,
      BackendBuildProfileDefines.sentryEnabled: false,
      BackendBuildProfileDefines.serverFreeTierEnabled: false,
    },
    flutterAppFlavor: BackendBuildProfile.internalStagingFlutterFlavor,
    expectedPublishableKeySha256: sha256
        .convert(utf8.encode(_profileFakeKey))
        .toString(),
  );
}

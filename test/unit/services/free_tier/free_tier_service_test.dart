// SPDX-License-Identifier: MIT
import '../../../helpers/deployment_fixtures.dart';

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';

import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

class _MockDio extends Mock implements Dio {}

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  late _MockDio dio;
  late List<String> logLines;

  setUpAll(() {
    registerFallbackValue(Options());
  });

  setUp(() {
    dio = _MockDio();
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    AppConfig.debugApplePureByokOverride = false;
  });

  tearDown(AppLogger.instance.clearSessionSink);

  tearDown(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    AppConfig.debugApplePureByokOverride = null;
  });

  test('disabled profile blocks every direct request', () async {
    BackendBuildProfile.debugSelectedOverride = _internalProfile();
    final service = FreeTierService(
      deviceId: const UuidFixture().value,
      dio: dio,
    );

    await expectLater(
      service.issueAdmission(nonce: const UuidFixture().value),
      throwsA(
        isA<OpenRouterException>().having(
          (error) => error.code,
          'code',
          ApiErrorCode.freeTierUnavailable,
        ),
      ),
    );
    expect(
      (await service.getStatus()).availability,
      FreeTierAvailability.unavailable,
    );
    expect(await service.getModels(), isEmpty);
    verifyNever(
      () =>
          dio.post<Map<String, dynamic>>(any(), options: any(named: 'options')),
    );
    verifyNever(() => dio.get<dynamic>(any(), options: any(named: 'options')));
    verifyNever(() => dio.get<dynamic>(any()));
  });

  test('getStatus parses availability and reset timestamp', () async {
    when(
      () => dio.get<dynamic>(any(), options: any(named: 'options')),
    ).thenAnswer(
      (_) async => Response<dynamic>(
        requestOptions: RequestOptions(path: '/status'),
        data: {
          'messages_used': 4,
          'messages_limit': 10,
          'is_exhausted': false,
          'available': true,
          'resets_at': '2026-07-13T00:00:00Z',
        },
      ),
    );
    final service = FreeTierService(
      deviceId: const UuidFixture().value,
      dio: dio,
    );

    final status = await service.getStatus();

    expect(status.availability, FreeTierAvailability.available);
    expect(status.messagesRemaining, 6);
    expect(status.resetsAt, DateTime.utc(2026, 7, 13));
  });

  for (final timeout in <Object>[
    for (final type in [
      DioExceptionType.connectionTimeout,
      DioExceptionType.sendTimeout,
      DioExceptionType.receiveTimeout,
    ])
      DioException(
        requestOptions: RequestOptions(path: '/status'),
        type: type,
      ),
    TimeoutException('status request timed out'),
  ]) {
    final label = timeout is DioException
        ? timeout.type.name
        : 'TimeoutException';
    test('getStatus returns timed-out unknown for $label', () async {
      when(
        () => dio.get<dynamic>(any(), options: any(named: 'options')),
      ).thenThrow(timeout);
      final service = FreeTierService(
        deviceId: const UuidFixture().value,
        dio: dio,
      );

      final status = await service.getStatus();

      expect(status.timedOut, isTrue);
      expect(status.availability, FreeTierAvailability.unknown);
      expect(
        logLines,
        contains(contains(LogEvents.authFreeTierStatusTimedOut.id)),
      );
      expect(
        logLines,
        isNot(contains(contains(LogEvents.authFreeTierStatusFailed.id))),
      );
    });
  }

  test('getStatus returns unknown on transport failure', () async {
    when(
      () => dio.get<dynamic>(any(), options: any(named: 'options')),
    ).thenThrow(
      DioException(
        requestOptions: RequestOptions(path: '/status'),
        type: DioExceptionType.connectionError,
      ),
    );
    final service = FreeTierService(
      deviceId: const UuidFixture().value,
      dio: dio,
    );

    final status = await service.getStatus();

    expect(status.availability, FreeTierAvailability.unknown);
    expect(status.messagesUsed, 0);
    expect(status.timedOut, isFalse);
    expect(logLines, contains(contains(LogEvents.authFreeTierStatusFailed.id)));
    expect(
      logLines,
      isNot(contains(contains(LogEvents.authFreeTierStatusTimedOut.id))),
    );
  });

  test('getStatus returns unknown on malformed response', () async {
    when(
      () => dio.get<dynamic>(any(), options: any(named: 'options')),
    ).thenAnswer(
      (_) async => Response<dynamic>(
        requestOptions: RequestOptions(path: '/status'),
        data: {'available': 'yes'},
      ),
    );
    final service = FreeTierService(
      deviceId: const UuidFixture().value,
      dio: dio,
    );

    final status = await service.getStatus();

    expect(status.availability, FreeTierAvailability.unknown);
  });

  test('issueAdmission returns only a valid server capability', () async {
    const token = 'abcdefghijklmnopqrstuvwxyzABCDEFGH012345678';
    Options? capturedOptions;
    when(
      () =>
          dio.post<Map<String, dynamic>>(any(), options: any(named: 'options')),
    ).thenAnswer((invocation) async {
      capturedOptions = invocation.namedArguments[#options] as Options?;
      return Response<Map<String, dynamic>>(
        requestOptions: RequestOptions(path: '/admission'),
        data: const {'admission_token': token},
      );
    });
    final service = FreeTierService(
      deviceId: const UuidFixture().value,
      dio: dio,
    );

    expect(
      await service.issueAdmission(nonce: const UuidFixture().value),
      token,
    );
    expect(
      capturedOptions?.headers?['X-Free-Tier-Admission-Nonce'],
      const UuidFixture().value,
    );
  });

  test('status sends the persisted admission capability', () async {
    const token = 'abcdefghijklmnopqrstuvwxyzABCDEFGH012345678';
    Options? capturedOptions;
    when(
      () => dio.get<dynamic>(any(), options: any(named: 'options')),
    ).thenAnswer((invocation) async {
      capturedOptions = invocation.namedArguments[#options] as Options?;
      return Response<dynamic>(
        requestOptions: RequestOptions(path: '/status'),
        data: {
          'messages_used': 0,
          'messages_limit': 10,
          'is_exhausted': false,
          'available': true,
        },
      );
    });
    final service = FreeTierService(
      deviceId: const UuidFixture().value,
      admissionToken: token,
      dio: dio,
    );

    await service.getStatus();

    expect(capturedOptions?.headers?['X-Free-Tier-Admission'], token);
  });
}

class UuidFixture {
  const UuidFixture();

  String get value => '550e8400-e29b-41d4-a716-446655440000';
}

const _profileFakeKey = 'synthetic-free-tier-profile-key';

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

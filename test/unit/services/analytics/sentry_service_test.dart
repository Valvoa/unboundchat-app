// SPDX-License-Identifier: MIT
import '../../../helpers/diagnostics_sdk_test_bridge.dart';
import '../../../helpers/deployment_fixtures.dart';
import '../../../support/sentry_boundary_harness.dart';

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AnalyticsService(emitRemotely: false).setEnabled(true);
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });

  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  test('internal profile runs the app without starting Sentry SDK', () async {
    BackendBuildProfile.debugSelectedOverride = _internalProfile();
    final analytics = AnalyticsService(defaultEnabled: true);
    final service = _ProfileGateSentryService(analytics: analytics);
    var appRunnerCalls = 0;

    await service.initialize(() => appRunnerCalls++);

    expect(appRunnerCalls, 1);
    expect(service.initializeCalls, 0);
    expect(service.isActive, isFalse);
  });

  test('in-place scrub removes canaries and preserves diagnostic identity', () {
    const apiKey = 'sk-abc123456789';
    const jwt = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyMTIzIn0.signature123';
    const email = 'private@example.test';
    const privatePath = '/home/private-user/project/lib/private.dart';
    const prompt = 'private prompt body should not leave device';
    const mechanismCanary = 'sensitive /home/user path sk-canary';
    const mechanismDescription = 'private mechanism description';
    final debugMeta = DebugMeta(
      images: [
        DebugImage(
          type: 'macho',
          debugId: '67e9247c-814e-392b-a027-dbde01d53ee8',
          imageAddr: '0x100000000',
        ),
      ],
    );
    final options = _privacyOptions();
    final event = SentryEvent(
      throwable: const _TestLoggableError('database_restore_failed'),
      message: SentryMessage(prompt, template: apiKey, params: [jwt]),
      transaction: privatePath,
      culprit: email,
      logger: email,
      serverName: apiKey,
      modules: {'private': jwt},
      debugMeta: debugMeta,
      tags: {
        'error_context': 'zone_error',
        'backup_state': 'idle',
        'Bad-Key': 'idle',
        'secret_value': apiKey,
      },
      user: SentryUser(id: jwt, email: email),
      request: SentryRequest(url: privatePath, data: prompt),
      contexts:
          Contexts(
              app: SentryApp(
                name: 'UnboundChat',
                version: '1.5.86',
                deviceAppHash: jwt,
              ),
              operatingSystem: SentryOperatingSystem(
                name: 'Android',
                version: '14',
              ),
              runtimes: [
                SentryRuntime(
                  name: 'Dart',
                  version: '3.9.0',
                  rawDescription: privatePath,
                ),
              ],
            )
            ..['unknown_context'] = prompt
            ..response = SentryResponse(bodySize: 42),
      exceptions: [
        SentryException(
          type: 'DatabaseRestoreException',
          value: prompt,
          stackTrace: SentryStackTrace(
            frames: [
              SentryStackFrame(
                absPath: privatePath,
                fileName: privatePath,
                function: 'restoreDatabase',
                contextLine: prompt,
                vars: {'prompt': prompt},
              ),
            ],
          ),
          mechanism: Mechanism(
            type: 'FlutterError',
            handled: false,
            description: mechanismDescription,
            data: {'anything': mechanismCanary},
          ),
          threadId: 7,
        ),
      ],
      breadcrumbs: [
        Breadcrumb(
          message: email,
          category: 'http',
          type: 'http',
          data: {
            'api_key': apiKey,
            'jwt': jwt,
            'email': email,
            'path': privatePath,
            'prompt': prompt,
            'attempt_count': 2,
            'backup_state': 'idle',
          },
        ),
      ],
    );
    final dynamic mutableEvent = event;
    mutableEvent.extra = {'prompt': prompt};

    final scrubbed = _scrub(options, event);

    expect(identical(scrubbed, event), isTrue);
    expect(scrubbed!.fingerprint, ['zone_error', 'database_restore_failed']);
    expect(scrubbed.tags, containsPair('error_coded', 'true'));
    expect(scrubbed.exceptions!.single.type, 'DatabaseRestoreException');
    expect(scrubbed.exceptions!.single.value, 'database_restore_failed');
    expect(scrubbed.exceptions!.single.mechanism?.type, 'FlutterError');
    expect(scrubbed.exceptions!.single.mechanism?.handled, isFalse);
    expect(scrubbed.exceptions!.single.threadId, 7);
    expect(identical(scrubbed.debugMeta, debugMeta), isTrue);
    expect(scrubbed.debugMeta!.images, hasLength(1));
    expect(scrubbed.debugMeta!.images.single.type, 'macho');
    expect(
      scrubbed.debugMeta!.images.single.debugId,
      '67e9247c-814e-392b-a027-dbde01d53ee8',
    );
    final frame = scrubbed.exceptions!.single.stackTrace!.frames.single;
    expect(frame.fileName, 'private.dart');
    expect(frame.function, 'restoreDatabase');
    expect(scrubbed.contexts.app?.name, 'UnboundChat');
    expect(scrubbed.contexts.operatingSystem?.name, 'Android');
    expect(scrubbed.contexts.runtimes.single.name, 'Dart');
    expect(scrubbed.contexts.runtimes.single.rawDescription, isNull);
    expect(scrubbed.contexts, isNot(contains('unknown_context')));
    expect(scrubbed.contexts.response, isNull);
    expect(scrubbed.user, isNull);
    expect(scrubbed.request, isNull);
    expect(scrubbed.transaction, isNull);
    expect(scrubbed.tags, isNot(contains('Bad-Key')));
    expect(scrubbed.breadcrumbs!.single.data, {
      'attempt_count': 2,
      'backup_state': 'idle',
    });

    final serialized = scrubbed.toJson().toString();
    for (final canary in [
      apiKey,
      jwt,
      email,
      privatePath,
      prompt,
      mechanismCanary,
      mechanismDescription,
    ]) {
      expect(serialized, isNot(contains(canary)));
    }
  });

  test(
    'configured scope and scrubber preserve only the UUID device id',
    () async {
      final analytics = AnalyticsService(
        emitRemotely: false,
        rpc: (name, parameters) async => 'recorded',
      );
      await analytics.initialize();
      final deviceId = analytics.deviceId!;
      final service = _SpySentryService(analytics: analytics);

      await service.initialize(() {});

      expect(service.persistentScope.user?.id, deviceId);
      final options = SentryFlutterOptions();
      service.configurePrivacyOptionsForTesting(options);
      final scrubbed = _scrub(
        options,
        SentryEvent(
          user: SentryUser(
            id: deviceId,
            username: 'private-user',
            email: 'marko@example.com',
            ipAddress: '192.0.2.1',
            geo: SentryGeo(city: 'Private City'),
            name: 'Private Name',
            data: {'private': 'value'},
          ),
        ),
      )!;

      expect(scrubbed.user?.id, deviceId);
      expect(scrubbed.user?.toJson(), {'id': deviceId});
    },
  );

  test('scrubber drops non-UUID users and usernames', () {
    final options = _privacyOptions();

    expect(
      _scrub(
        options,
        SentryEvent(user: SentryUser(id: 'marko@example.com')),
      )?.user,
      isNull,
    );
    expect(
      _scrub(
        options,
        SentryEvent(user: SentryUser(username: 'private-user')),
      )?.user,
      isNull,
    );
  });

  test('scrub preserves frame addresses required for symbolication', () {
    const privatePath = '/home/private-user/project/lib/private.dart';
    const functionCanary = 'private-function-canary';
    final safeFunctionPrefix = List.filled(200, 'f').join();
    final options = _privacyOptions();
    final event = SentryEvent(
      exceptions: [
        SentryException(
          type: 'StateError',
          value: functionCanary,
          stackTrace: SentryStackTrace(
            lang: 'native',
            frames: [
              SentryStackFrame(
                instructionAddr: '0x0000000000012345',
                imageAddr: '0x0000000000010000',
                platform: 'native',
              ),
              SentryStackFrame(
                fileName: privatePath,
                function: '$safeFunctionPrefix$functionCanary',
                package: privatePath,
                symbolAddr: '0x0000000000012300',
                rawFunction: '_kDartIsolateSnapshotInstructions',
                symbol: '_kDartIsolateSnapshotInstructions',
              ),
            ],
          ),
        ),
      ],
    );

    final scrubbed = _scrub(options, event)!;
    final stackTrace = scrubbed.exceptions!.single.stackTrace!;
    final frames = stackTrace.frames;

    expect(frames.first.toJson(), {
      'image_addr': '0x0000000000010000',
      'instruction_addr': '0x0000000000012345',
      'platform': 'native',
    });
    expect(stackTrace.lang, 'native');
    expect(frames.last.fileName, 'private.dart');
    expect(frames.last.package, 'private.dart');
    expect(frames.last.function, safeFunctionPrefix);
    expect(frames.last.symbolAddr, '0x0000000000012300');
    expect(frames.last.rawFunction, '_kDartIsolateSnapshotInstructions');
    expect(frames.last.symbol, '_kDartIsolateSnapshotInstructions');

    final serialized = scrubbed.toJson().toString();
    expect(serialized, isNot(contains(privatePath)));
    expect(serialized, isNot(contains(functionCanary)));
  });

  test(
    'scrub drops short shape-valid private strings from frame symbols, transaction and mechanism',
    () {
      const canary = 'private.canary';
      final options = _privacyOptions();
      final event = SentryEvent(
        transaction: canary,
        exceptions: [
          SentryException(
            type: 'StateError',
            value: null,
            mechanism: Mechanism(type: canary, handled: false),
            stackTrace: SentryStackTrace(
              frames: [
                SentryStackFrame(
                  function: 'run',
                  rawFunction: canary,
                  symbol: canary,
                  instructionAddr: '0x1',
                ),
              ],
            ),
          ),
        ],
      );

      final scrubbed = _scrub(options, event);

      expect(scrubbed, isNotNull);
      final exception = scrubbed!.exceptions!.single;
      final frame = exception.stackTrace!.frames.single;
      expect(exception.mechanism?.type, 'generic');
      expect(scrubbed.transaction, isNull);
      expect(frame.rawFunction, isNull);
      expect(frame.symbol, isNull);
      expect(scrubbed.toJson().toString(), isNot(contains(canary)));

      for (final type in const [
        'FlutterError',
        'PlatformDispatcher.onError',
        'runZonedGuarded',
        'isolateError',
        'generic',
        'OSError',
        'SentryHttpClient',
        'platformException',
      ]) {
        final kept = _scrub(
          options,
          SentryEvent(
            exceptions: [
              SentryException(
                type: 'StateError',
                value: null,
                mechanism: Mechanism(type: type, handled: false),
              ),
            ],
          ),
        );
        expect(kept!.exceptions!.single.mechanism?.type, type, reason: type);
      }
    },
  );

  test('beforeSend and beforeBreadcrumb fail closed on internal throws', () {
    final options = _privacyOptions();

    expect(_scrub(options, _ThrowingEvent()), isNull);
    final throwingBreadcrumb = _ThrowingBreadcrumb();
    expect(options.beforeBreadcrumb!(throwingBreadcrumb, Hint()), isNull);
  });

  test('fingerprints coded, uncoded, invalid, and migration distinctly', () {
    final options = _privacyOptions();

    final first = _scrub(
      options,
      SentryEvent(
        throwable: const _TestLoggableError('first_error'),
        tags: {'error_context': 'zone_error'},
      ),
    )!;
    final second = _scrub(
      options,
      SentryEvent(
        throwable: const _TestLoggableError('second_error'),
        tags: {'error_context': 'zone_error'},
      ),
    )!;
    final uncoded = _scrub(
      options,
      SentryEvent(
        throwable: StateError('private prose'),
        tags: {'error_context': 'zone_error'},
      ),
    )!;
    final invalid = _scrub(
      options,
      SentryEvent(
        throwable: const _TestLoggableError('INVALID-CODE'),
        tags: {'error_context': 'zone_error'},
      ),
    )!;
    final migration = _scrub(
      options,
      SentryEvent(
        message: SentryMessage('legacy_guest_migration_outcome'),
        tags: {'migration_outcome': 'degraded'},
      ),
    )!;

    expect(first.fingerprint, ['zone_error', 'first_error']);
    expect(second.fingerprint, ['zone_error', 'second_error']);
    expect(first.fingerprint, isNot(second.fingerprint));
    expect(uncoded.fingerprint, ['{{ default }}', 'zone_error', 'uncoded']);
    expect(invalid.fingerprint, uncoded.fingerprint);
    expect(first.tags, containsPair('error_coded', 'true'));
    expect(second.tags, containsPair('error_coded', 'true'));
    expect(uncoded.tags, containsPair('error_coded', 'false'));
    expect(invalid.tags, containsPair('error_coded', 'false'));
    expect(migration.fingerprint, [
      'legacy_guest_migration_outcome',
      'degraded',
    ]);
    expect(migration.tags, {'migration_outcome': 'degraded'});
  });

  test('derives SDK mechanism labels and extracts synthetic error codes', () {
    final options = _privacyOptions();
    final flutter = _scrub(
      options,
      SentryEvent(
        throwable: ThrowableMechanism(
          Mechanism(type: 'FlutterError', handled: false),
          const _TestLoggableError('flutter_layout_failed'),
        ),
      ),
    )!;
    final platform = _scrub(
      options,
      SentryEvent(
        throwable: ThrowableMechanism(
          Mechanism(type: 'PlatformDispatcher.onError', handled: true),
          StateError('private prose'),
        ),
      ),
    )!;

    expect(flutter.tags, containsPair('error_context', 'flutter_error'));
    expect(flutter.tags, containsPair('error_code', 'flutter_layout_failed'));
    expect(flutter.fingerprint, ['flutter_error', 'flutter_layout_failed']);
    expect(platform.tags, containsPair('error_context', 'platform_error'));
    expect(platform.fingerprint, [
      '{{ default }}',
      'platform_error',
      'uncoded',
    ]);
  });

  test(
    'captureException passes the object and LoggableError scope tags',
    () async {
      final service = _SpySentryService(
        analytics: AnalyticsService(defaultEnabled: true),
      );
      await service.initialize(() {});
      const error = _TestLoggableError('database_restore_failed');
      final stack = StackTrace.current;

      service.captureException(error, stack, 'zone_error');
      await Future<void>.delayed(Duration.zero);

      final capture = service.captures.single;
      expect(identical(capture.error, error), isTrue);
      expect(identical(capture.stackTrace, stack), isTrue);
      expect(capture.tags, containsPair('error_context', 'zone_error'));
      expect(
        capture.tags,
        containsPair('error_code', 'database_restore_failed'),
      );
      expect(capture.user, isNull);
    },
  );

  test('capture-time scope preserves the configured device user', () async {
    final analytics = AnalyticsService(
      emitRemotely: false,
      rpc: (name, parameters) async => 'recorded',
    );
    await analytics.initialize();
    final service = _SpySentryService(analytics: analytics);
    await service.initialize(() {});

    service.captureException(StateError('private prose'));
    await Future<void>.delayed(Duration.zero);

    expect(service.captures.single.user?.id, analytics.deviceId);
  });

  test('telemetry opt-out clears the Sentry device user', () async {
    final analytics = AnalyticsService(
      emitRemotely: false,
      rpc: (name, parameters) async => 'recorded',
    );
    await analytics.initialize();
    expect(analytics.deviceId, isNotNull);
    final boundary = SentryBoundaryHarness();
    final service = boundary.serviceFor(analytics);
    addTearDown(Sentry.close);
    addTearDown(service.dispose);
    await service.initialize(() {});
    late Scope original;
    await Sentry.configureScope((scope) {
      original = scope;
    });
    expect(original.user?.id, analytics.deviceId);
    await original.setTag('session_id', 'previous');

    await analytics.setEnabled(false);
    await service.setEnabled(false);

    expect(service.isEnabled, isFalse);
    expect(Sentry.isEnabled, isFalse);
    // Inspect the next SDK scope before the app sets its new identity.
    await analytics.setEnabled(true);
    await boundary.startSdk(service.privacyPolicy);
    late Scope fresh;
    await Sentry.configureScope((scope) {
      fresh = scope;
    });
    expect(fresh, isNot(same(original)));
    expect(fresh.user, isNull);
    expect(fresh.tags, isNot(contains('session_id')));
  });

  test('pre-init queue is bounded, ordered, and drains exactly once', () async {
    final service = _SpySentryService(
      analytics: AnalyticsService(defaultEnabled: true),
    );
    final errors = List.generate(35, _IndexedError.new);
    for (final error in errors) {
      service.captureException(error, StackTrace.current, 'zone_error');
    }

    expect(service.pendingCaptureCountForTesting, 32);
    expect(service.droppedCaptureCountForTesting, 3);
    expect(service.captures, isEmpty);

    await service.initialize(() {});
    await Future<void>.delayed(Duration.zero);

    expect(service.pendingCaptureCountForTesting, 0);
    expect(service.captures, hasLength(32));
    expect(service.captures.map((capture) => capture.error), errors.skip(3));
    expect(
      service.captures.every(
        (capture) => capture.tags.containsKey('capture_delayed_ms'),
      ),
      isTrue,
    );

    await service.initialize(() {});
    expect(service.captures, hasLength(32));
  });

  test('rejected initialization clears queue without sending', () async {
    final service = _RejectingSentryService(
      analytics: AnalyticsService(defaultEnabled: true),
    );
    service.captureException(StateError('private prose'));

    await service.initialize(() {});

    expect(service.pendingCaptureCountForTesting, 0);
    expect(service.initializationRejectedForTesting, isTrue);
    expect(service.captures, isEmpty);
  });

  test(
    'addBreadcrumb keeps valid event names and rejects invalid names',
    () async {
      final service = _SpySentryService(
        analytics: AnalyticsService(defaultEnabled: true),
      );
      await service.initialize(() {});

      service.addBreadcrumb(
        'backup.completed',
        category: 'app',
        type: 'default',
      );
      service.addBreadcrumb('private prompt body');

      expect(service.breadcrumbs, hasLength(1));
      expect(service.breadcrumbs.single.message, 'backup.completed');
      expect(service.breadcrumbs.single.category, 'app');
    },
  );

  test('breadcrumb data scrubber keeps exactly the safe subset', () async {
    final service = _SpySentryService(
      analytics: AnalyticsService(defaultEnabled: true),
    );
    await service.initialize(() {});
    service.addBreadcrumb(
      'sync.push.started',
      category: 'app',
      data: {
        'attempt_count': 2,
        'state': 'ready',
        'too_long': 'a' * 81,
        'Uppercase': 'blocked',
        'nested': <String, Object?>{'private': 'value'},
      },
    );

    final options = _privacyOptions();
    final scrubbed = options.beforeBreadcrumb!(
      service.breadcrumbs.single,
      Hint(),
    )!;

    expect(scrubbed.data, {'attempt_count': 2, 'state': 'ready'});
  });

  test('navigation breadcrumbs normalize concrete and unknown routes', () {
    final options = _privacyOptions();
    final detail = options.beforeBreadcrumb!(
      Breadcrumb(
        message: '/chat/123',
        category: 'navigation',
        type: 'navigation',
      ),
      Hint(),
    )!;
    const title = 'Private Conversation Title';
    final unknown = options.beforeBreadcrumb!(
      Breadcrumb(
        message: '/chat/$title',
        category: 'navigation',
        type: 'navigation',
      ),
      Hint(),
    )!;

    expect(detail.message, 'chat.detail');
    expect(unknown.message, 'route.other');
    expect(unknown.toJson().toString(), isNot(contains(title)));
    final event = _scrub(options, SentryEvent(breadcrumbs: [detail, unknown]))!;
    expect(event.breadcrumbs!.map((crumb) => crumb.message), [
      'chat.detail',
      'route.other',
    ]);
    expect(event.toJson().toString(), isNot(contains(title)));
  });

  test('unknown tags require safe key, length, redaction, and grammar', () {
    final previous = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {};
    addTearDown(() => debugPrint = previous);
    final options = _privacyOptions();
    const jwt = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyMTIzIn0.signature123';
    final event = _scrub(
      options,
      SentryEvent(
        tags: {
          'backup_state': 'idle',
          'secret_value': 'sk-abc123456789',
          'jwt_value': jwt,
          'email_value': 'private@example.test',
          'too_long': 'a' * 81,
          'Bad-Key': 'idle',
          'platform': 'private-platform',
          'sync_state': 'syncing',
        },
      ),
    )!;

    expect(event.tags!.containsKey('backup_state'), isFalse);
    expect(event.tags, isNot(contains('secret_value')));
    expect(event.tags, isNot(contains('jwt_value')));
    expect(event.tags, isNot(contains('email_value')));
    expect(event.tags, isNot(contains('too_long')));
    expect(event.tags, isNot(contains('Bad-Key')));
    expect(event.tags, containsPair('platform', 'unknown'));
    expect(event.tags, containsPair('sync_state', 'syncing'));
  });

  test(
    'setEnabled reinitializes after opt-out and disabling still closes',
    () async {
      final analytics = AnalyticsService();
      await analytics.setEnabled(false);
      final service = _SpySentryService(analytics: analytics);

      await service.initialize(() {});
      expect(service.initializeCalls, 0);
      expect(service.isActive, isFalse);

      await analytics.setEnabled(true);
      await service.setEnabled(true);
      expect(service.initializeCalls, 1);
      expect(service.isActive, isTrue);

      await service.setEnabled(false);
      expect(service.closeCalls, 1);
      expect(service.isActive, isFalse);
    },
  );

  test('asynchronous migration capture failure emits degraded event', () async {
    final logLines = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final service = _AsyncFailingMigrationSentryService(
      analytics: AnalyticsService(defaultEnabled: true),
    );
    await service.initialize(() {});

    service.captureLegacyGuestMigrationOutcome(
      outcome: LegacyGuestMigrationOutcome.success,
      stage: 'persistingCompletion',
      sanitizedErrorType: null,
      schemaFrom: 40,
      schemaTo: 40,
      itemCount: 1,
      elapsedMs: 1,
      attempt: LegacyGuestMigrationAttempt.initial,
    );
    await Future<void>.delayed(Duration.zero);

    final events = logLines
        .where(
          (line) => line.contains(LogEvents.analyticsSentryCaptureDegraded.id),
        )
        .toList();
    expect(events, hasLength(1));
    expect(events.single, contains('phase=migration_outcome'));
    expect(events.single, contains('errorType=StateError'));
    expect(events.single, isNot(contains('private migration detail')));
  });

  test('the plan tag is a four-value cohort label and nothing else', () {
    final options = _privacyOptions();

    for (final allowed in ['free', 'trial', 'pro', 'unknown']) {
      final scrubbed = _scrub(options, SentryEvent(tags: {'plan': allowed}));
      expect(scrubbed!.tags!['plan'], allowed);
    }

    // Anything outside the cohort — a raw product id, a price, a user's own
    // string — collapses to 'unknown' rather than reaching Sentry. The tag is
    // a cohort label; it is not an entitlement record.
    for (final rejected in [
      'pro_monthly',
      'enterprise',
      'marko@example.com',
      '',
    ]) {
      final scrubbed = _scrub(options, SentryEvent(tags: {'plan': rejected}));
      expect(scrubbed!.tags!['plan'], 'unknown', reason: rejected);
    }
  });

  group('crash-probe builds', () {
    Future<Map<String, String>> capturedTags({
      required bool crashProbeEnabled,
    }) async {
      final analytics = AnalyticsService(
        emitRemotely: false,
        rpc: (name, parameters) async => 'recorded',
      );
      await analytics.initialize();
      final service = _SpySentryService(
        analytics: analytics,
        crashProbeEnabled: crashProbeEnabled,
      );
      await service.initialize(() {});

      service.captureException(StateError('probe'));
      await Future<void>.delayed(Duration.zero);
      return service.captures.single.tags;
    }

    String? environment({required bool crashProbeEnabled}) {
      final options = SentryFlutterOptions();
      SentryService(
        analytics: AnalyticsService(),
        crashProbeEnabled: crashProbeEnabled,
      ).configureEnvironmentForTesting(options);
      return options.environment;
    }

    test('report under the verification environment and tag', () async {
      expect(environment(crashProbeEnabled: true), 'verification');
      expect(
        (await capturedTags(crashProbeEnabled: true))['crash_probe'],
        'true',
      );
    });

    test(
      'leave ordinary builds untagged and in their usual environment',
      () async {
        // Tests run in debug mode; release builds take 'production' instead.
        expect(environment(crashProbeEnabled: false), 'debug');
        expect(
          await capturedTags(crashProbeEnabled: false),
          isNot(contains('crash_probe')),
        );
      },
    );

    test('keep the probe markers through the scrubber', () {
      final options = _privacyOptions();

      final scrubbed = _scrub(
        options,
        SentryEvent(environment: 'verification', tags: {'crash_probe': 'true'}),
      );

      expect(scrubbed!.environment, 'verification');
      expect(scrubbed.tags!['crash_probe'], 'true');
      final forged = _scrub(
        options,
        SentryEvent(tags: {'crash_probe': 'maybe'}),
      );
      expect(forged!.tags!.containsKey('crash_probe'), isFalse);
    });
  });
}

SentryFlutterOptions _privacyOptions() {
  final service = SentryService(
    analytics: AnalyticsService(defaultEnabled: true),
  );
  final options = SentryFlutterOptions();
  service.configurePrivacyOptionsForTesting(options);
  return options;
}

SentryEvent? _scrub(SentryFlutterOptions options, SentryEvent event) {
  final result = options.beforeSend!(event, Hint());
  expect(result, isA<SentryEvent?>());
  return result as SentryEvent?;
}

final class _TestLoggableError with LoggableError implements Exception {
  const _TestLoggableError(this.errorCode);

  @override
  final String errorCode;
}

final class _IndexedError implements Exception {
  const _IndexedError(this.index);

  final int index;
}

final class _ThrowingEvent extends SentryEvent {
  @override
  dynamic get throwable => throw StateError('adversarial getter');
}

final class _ThrowingBreadcrumb extends Breadcrumb {
  _ThrowingBreadcrumb() : super(message: 'safe_event');

  @override
  Map<String, dynamic>? get data => throw StateError('adversarial getter');
}

final class _CapturedException {
  const _CapturedException({
    required this.error,
    required this.stackTrace,
    required this.tags,
    required this.user,
  });

  final Object error;
  final StackTrace? stackTrace;
  final Map<String, String> tags;
  final SentryUser? user;
}

class _SpySentryService extends SdkTestSentryService {
  _SpySentryService({required super.analytics, super.crashProbeEnabled});

  final captures = <_CapturedException>[];
  final breadcrumbs = <Breadcrumb>[];
  final persistentScope = Scope(SentryOptions());
  int initializeCalls = 0;
  int closeCalls = 0;

  @override
  bool get isSdkConfigured => true;

  @override
  Future<void> initializeSdk(AppRunner appRunner) async {
    initializeCalls++;
    await appRunner();
  }

  @override
  Future<void> closeSdk() async {
    closeCalls++;
  }

  @override
  Future<SentryId> captureExceptionForTest({
    required Object throwable,
    StackTrace? stackTrace,
    ScopeCallback? withScope,
  }) async {
    final scope = persistentScope.clone();
    await withScope?.call(scope);
    captures.add(
      _CapturedException(
        error: throwable,
        stackTrace: stackTrace,
        tags: scope.tags,
        user: scope.user,
      ),
    );
    return const SentryId.empty();
  }

  @override
  FutureOr<void> configureSdkScope(ScopeCallback callback) =>
      callback(persistentScope);

  @override
  Future<void> recordSdkBreadcrumbForTest(Breadcrumb breadcrumb) async {
    breadcrumbs.add(breadcrumb);
  }
}

final class _ProfileGateSentryService extends SdkTestSentryService {
  _ProfileGateSentryService({required super.analytics});

  int initializeCalls = 0;

  @override
  Future<void> initializeSdk(AppRunner appRunner) async {
    initializeCalls++;
    await appRunner();
  }
}

const _profileFakeKey = 'synthetic-sentry-profile-key';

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

final class _RejectingSentryService extends _SpySentryService {
  _RejectingSentryService({required super.analytics});

  @override
  bool get isSdkConfigured => false;
}

final class _AsyncFailingMigrationSentryService extends _SpySentryService {
  _AsyncFailingMigrationSentryService({required super.analytics});

  @override
  Future<SentryId> captureEvent(SentryEvent event) =>
      Future<SentryId>.error(StateError('private migration detail'));
}

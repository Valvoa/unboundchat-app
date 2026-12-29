// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/error_throttle_service.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ErrorThrottleService service;

  setUp(() {
    SharedPreferences.setMockInitialValues({
      AnalyticsService.enabledPreferenceKey: true,
      'analytics_enabled_explicit': true,
    });
    service = ErrorThrottleService.forTesting();
  });

  group('ErrorThrottleService', () {
    test('allows first error through', () {
      final result = service.shouldLogError(Exception('Test error'));

      expect(result.shouldLog, isTrue);
      expect(result.throttleMessage, isNull);
    });

    test('allows up to 5 identical errors through', () {
      final error = Exception('Same error');

      for (var i = 0; i < 5; i++) {
        final result = service.shouldLogError(error);
        expect(result.shouldLog, isTrue, reason: 'Error $i should be allowed');
      }
    });

    test('throttles 6th identical error with message', () {
      final error = Exception('Repeated error');

      // First 5 pass through
      for (var i = 0; i < 5; i++) {
        service.shouldLogError(error);
      }

      // 6th gets throttle message
      final result = service.shouldLogError(error);
      expect(result.shouldLog, isFalse);
      expect(result.throttleMessage, isNotNull);
      expect(result.throttleMessage, contains('throttled'));
    });

    test('silently suppresses 7th+ identical errors', () {
      final error = Exception('Flood error');

      // Burn through first 6
      for (var i = 0; i < 6; i++) {
        service.shouldLogError(error);
      }

      // 7th and beyond: silent suppression
      final result = service.shouldLogError(error);
      expect(result.shouldLog, isFalse);
      expect(result.throttleMessage, isNull);
    });

    test('different error codes do not collapse', () {
      const error1 = _FirstCodedError('first_code');
      const error2 = _SecondCodedError('second_code');

      // 5 of each
      for (var i = 0; i < 5; i++) {
        expect(
          service.shouldLogError(error1, eventLabel: 'zone_error').shouldLog,
          isTrue,
        );
        expect(
          service.shouldLogError(error2, eventLabel: 'zone_error').shouldLog,
          isTrue,
        );
      }

      // 6th of each independently throttled
      expect(
        service.shouldLogError(error1, eventLabel: 'zone_error').shouldLog,
        isFalse,
      );
      expect(
        service.shouldLogError(error2, eventLabel: 'zone_error').shouldLog,
        isFalse,
      );
      expect(service.getThrottledErrorStats(), {
        'zone_error:first_code': 6,
        'zone_error:second_code': 6,
      });
    });

    test('same error code across runtime types shares one bucket', () {
      const errors = <Object>[
        _FirstCodedError('shared_code'),
        _SecondCodedError('shared_code'),
      ];

      for (var index = 0; index < 5; index++) {
        expect(
          service
              .shouldLogError(
                errors[index % errors.length],
                eventLabel: 'platform_error',
              )
              .shouldLog,
          isTrue,
        );
      }
      expect(
        service
            .shouldLogError(errors.last, eventLabel: 'platform_error')
            .shouldLog,
        isFalse,
      );
      expect(service.getThrottledErrorStats(), {
        'platform_error:shared_code': 6,
      });
    });

    test('groups auth network errors without retaining their URI', () {
      const firstSecretHost = 'private-one.example.test';
      const secondSecretHost = 'private-two.example.test';
      final errors = [
        _FakeError(
          'AuthRetryableFetchException: uri=https://$firstSecretHost/v1',
        ),
        _FakeError(
          'AuthRetryableFetchException: uri=https://$secondSecretHost/v2',
        ),
      ];

      late ({
        bool shouldLog,
        String? throttleMessage,
        int? count,
        String? errorCode,
      })
      result;
      for (var i = 0; i < 6; i++) {
        result = service.shouldLogError(errors[i % errors.length]);
      }

      final stats = service.getThrottledErrorStats();
      expect(stats, {'error:auth_network': 6});
      expect(result.throttleMessage, isNot(contains(firstSecretHost)));
      expect(result.throttleMessage, isNot(contains(secondSecretHost)));
    });

    test('groups network errors without retaining their host', () {
      const secretHost = 'private-api.example.test';
      final error = _FakeError(
        "SocketException: OS Error: host lookup: '$secretHost'",
      );

      for (var i = 0; i < 6; i++) {
        service.shouldLogError(error);
      }

      final stats = service.getThrottledErrorStats();
      expect(stats, {'error:network': 6});
      expect(stats.toString(), isNot(contains(secretHost)));
    });

    test('getThrottledErrorStats returns only throttled errors', () {
      final error = Exception('Flood');

      // 10 occurrences (5 pass, 5 throttled)
      for (var i = 0; i < 10; i++) {
        service.shouldLogError(error);
      }

      final stats = service.getThrottledErrorStats();
      expect(stats.length, 1);
      expect(stats.values.first, 10);
    });

    test('getTotalSuppressedCount counts suppressed errors', () {
      final error = Exception('Suppressed');

      // 8 occurrences = 3 suppressed (after 5 allowed)
      for (var i = 0; i < 8; i++) {
        service.shouldLogError(error);
      }

      expect(service.getTotalSuppressedCount(), 3);
    });

    test('summary retains bounded context for long declared error codes', () {
      final lines = <String>[];
      final logger = AppLogger.instance;
      final previous = logger.settings;
      logger.updateSettings(previous.copyWith(debugEnabled: true));
      logger.installSessionSink(lines.add);
      addTearDown(() {
        logger.clearSessionSink();
        logger.updateSettings(previous);
      });
      const code =
          AppErrorCode.subscriptionDeviceRegistrationCheckOutcomeUnknown;
      for (var index = 0; index < 6; index++) {
        service.shouldLogError(
          const _FirstCodedError(code),
          eventLabel: 'platform_error',
        );
      }

      service.logThrottleSummary();

      final line = lines.singleWhere(
        (line) =>
            line.contains('event=performance.error_throttle_bucket.trace'),
      );
      expect(line, contains('bucket=${recoveryToken('platform_error:$code')}'));
      expect(line, contains('count=6'));
      expect(line, isNot(contains('invalid_token')));
    });

    test('reset clears all trackers', () {
      final error = Exception('To be cleared');

      for (var i = 0; i < 10; i++) {
        service.shouldLogError(error);
      }

      service.reset();

      // After reset, error should pass through again
      final result = service.shouldLogError(error);
      expect(result.shouldLog, isTrue);
      expect(service.getThrottledErrorStats(), isEmpty);
    });

    test(
      'summary is local-only and cannot re-enter remote telemetry',
      () async {
        final remoteCalls = <Map<String, dynamic>>[];
        final analytics = AnalyticsService(
          emitRemotely: true,
          rpc: (name, parameters) async {
            remoteCalls.add(parameters);
            return 'recorded';
          },
        );
        await analytics.initialize();
        remoteCalls.clear();
        final logger = AppLogger.instance;
        logger.installRemoteSink(analytics);
        addTearDown(logger.clearRemoteSink);

        for (var index = 0; index < 6; index++) {
          service.shouldLogError(
            const _FirstCodedError('summary_code'),
            eventLabel: 'zone_error',
          );
        }
        service.logThrottleSummary();
        await Future<void>.delayed(Duration.zero);

        expect(remoteCalls, isEmpty);
      },
    );

    test('persistent throttle summaries keep counting suppressed errors', () {
      var now = DateTime.utc(2026, 8, 2, 10);
      final clockedService = ErrorThrottleService.forTesting(clock: () => now);
      final error = _FakeError('SocketException: repeated outage');

      late ({
        bool shouldLog,
        String? throttleMessage,
        int? count,
        String? errorCode,
      })
      firstNotice;
      for (var index = 0; index < 6; index++) {
        firstNotice = clockedService.shouldLogError(
          error,
          eventLabel: 'zone_error',
        );
      }
      expect(firstNotice.count, 1);
      expect(firstNotice.errorCode, 'network');

      now = now.add(const Duration(minutes: 5));
      final secondNotice = clockedService.shouldLogError(
        error,
        eventLabel: 'zone_error',
      );
      now = now.add(const Duration(minutes: 5));
      final thirdNotice = clockedService.shouldLogError(
        error,
        eventLabel: 'zone_error',
      );

      expect(secondNotice.throttleMessage, isNotNull);
      expect(thirdNotice.throttleMessage, isNotNull);
      expect(secondNotice.count, greaterThan(firstNotice.count!));
      expect(thirdNotice.count, greaterThan(secondNotice.count!));
      expect(secondNotice.errorCode, 'network');
      expect(thirdNotice.errorCode, 'network');
    });

    test('forwarded throttle evidence never contains error prose', () {
      const email = 'person@example.com';
      const url = 'https://private.example.test/account';
      final error = _FakeError('request for $email failed at $url');

      late ({
        bool shouldLog,
        String? throttleMessage,
        int? count,
        String? errorCode,
      })
      notice;
      for (var index = 0; index < 6; index++) {
        notice = service.shouldLogError(error, eventLabel: 'zone_error');
      }

      final emittedFields = <String, LogValue>{
        'count': LogValue.count(notice.count!),
        'errorCode': LogValue.errorCode(notice.errorCode!),
      };
      expect(emittedFields['count']!.encoded, '1');
      expect(emittedFields['errorCode']!.encoded, 'other');
      expect(emittedFields.toString(), isNot(contains(email)));
      expect(emittedFields.toString(), isNot(contains(url)));
      expect(notice.throttleMessage, isNot(contains(email)));
      expect(notice.throttleMessage, isNot(contains(url)));
    });
  });
}

/// Helper to create errors with specific toString output
class _FakeError {
  final String message;
  _FakeError(this.message);

  @override
  String toString() => message;
}

final class _FirstCodedError with LoggableError implements Exception {
  const _FirstCodedError(this.errorCode);

  @override
  final String errorCode;
}

final class _SecondCodedError with LoggableError implements Exception {
  const _SecondCodedError(this.errorCode);

  @override
  final String errorCode;
}

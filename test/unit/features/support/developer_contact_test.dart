// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/constants/api_constants.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/support/data/repositories/developer_contact_repository.dart';
import 'package:unboundchat/features/support/presentation/widgets/contact_developer_sheet.dart';
import 'package:unboundchat/features/support/domain/developer_contact.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_app.dart';

void main() {
  group('DeveloperContactPayload', () {
    test('normalizes reply email in the wire field and stored message', () {
      final fields = DeveloperContactPayload.build(
        replyEmail: '  sender+help@example.com  ',
        reason: ContactReason.question,
        source: ContactSource.settings,
      ).toSupportRequestFields();
      expect(fields['replyEmail'], 'sender+help@example.com');
      expect(
        fields['message'],
        contains('Reply email: sender+help@example.com'),
      );
    });

    test(
      'rejects missing, malformed, oversized and injected email addresses',
      () {
        for (final email in [
          '',
          '   ',
          'sender',
          'sender@example',
          'sender @example.com',
          'sender@example.com\r\nBcc: other@example.com',
          'sender@example.com\n',
          'sender@example.com\u0000',
          'Name <sender@example.com>',
          'a@example.com,b@example.com',
          '${'a' * 243}@example.com',
        ]) {
          expect(DeveloperContactPayload.isValidReplyEmail(email), isFalse);
          expect(
            () => DeveloperContactPayload.build(
              replyEmail: email,
              reason: ContactReason.question,
              source: ContactSource.settings,
            ),
            throwsArgumentError,
          );
        }
      },
    );

    test(
      'repository rejects invalid email before reading logs or sending',
      () async {
        var logReads = 0;
        var sends = 0;
        final repository = DeveloperContactRepository(
          analytics: _FakeAnalyticsService(),
          logReader: () async {
            logReads++;
            return '';
          },
          sendOverride: (_) async {
            sends++;
          },
        );
        await expectLater(
          repository.submit(
            replyEmail: '',
            reason: ContactReason.question,
            source: ContactSource.settings,
            includeLogs: true,
          ),
          throwsArgumentError,
        );
        expect(logReads, 0);
        expect(sends, 0);
      },
    );

    test('trims and bounds content, note, and attached logs', () {
      final content =
          ' ${List.filled(DeveloperContactPayload.maxContentExcerptCharacters + 10, 'x').join()} ';
      final note =
          ' ${List.filled(DeveloperContactPayload.maxUserNoteCharacters + 10, 'y').join()} ';
      final logs = List.filled(
        DeveloperContactPayload.maxLogCharacters + 25,
        'z',
      ).join();

      final payload = DeveloperContactPayload.build(
        replyEmail: 'sender@example.com',
        reason: ContactReason.bug,
        source: ContactSource.messageActions,
        userNote: note,
        content: content,
        logs: logs,
        logsIncluded: true,
        modelId: 'openai/gpt-4o-mini',
        messageRole: 'assistant',
        messageStatus: 'sent',
      );

      // Value-object invariants: content/note bounded, log excerpt keeps the
      // (larger) stored cap, provider derived from the model id.
      expect(
        payload.contentExcerpt,
        hasLength(DeveloperContactPayload.maxContentExcerptCharacters),
      );
      expect(
        payload.userNote,
        hasLength(DeveloperContactPayload.maxUserNoteCharacters),
      );
      expect(payload.logs, hasLength(DeveloperContactPayload.maxLogCharacters));
      expect(payload.provider, 'openai');
      expect(payload.contentTruncated, isTrue);
      expect(payload.logsIncluded, isTrue);
      expect(payload.logsTruncated, isTrue);

      // Processor serialization: structured fields are folded into the
      // message body, and the embedded log tail uses the tighter email cap.
      final fields = payload.toSupportRequestFields();
      expect(
        fields.keys,
        unorderedEquals(['subject', 'message', 'replyEmail', 'context']),
      );
      expect((fields['context'] as Map<String, dynamic>).keys.toSet(), {
        'reason',
        'provider',
        'model_id',
        'message_role',
        'message_status',
      });
      expect(fields, isNot(contains('access_key')));
      final subject = fields['subject'] as String;
      expect(subject, contains('bug'));
      final message = fields['message'] as String;
      expect(message, contains('Reason: bug'));
      expect(message, contains('Provider: openai'));
      expect(message, contains('Model: openai/gpt-4o-mini'));
      expect(message, contains('--- LOGS'));

      // The log tail embedded in the email is capped to maxLogCharactersEmail.
      final logsSection = message.substring(message.indexOf('--- LOGS'));
      expect(
        'z'.allMatches(logsSection).length,
        DeveloperContactPayload.maxLogCharactersEmail,
      );
    });

    test('keeps the tail of the log (most recent output)', () {
      final logs =
          'OLDEST${List.filled(DeveloperContactPayload.maxLogCharacters, '.').join()}NEWEST';

      final excerpt = DeveloperContactPayload.logsExcerptFrom(logs);

      expect(excerpt, isNotNull);
      expect(excerpt, hasLength(DeveloperContactPayload.maxLogCharacters));
      expect(excerpt!.endsWith('NEWEST'), isTrue);
      expect(excerpt.startsWith('OLDEST'), isFalse);
    });

    test('bounds the aggregate native processor payload', () {
      final payload = DeveloperContactPayload.build(
        replyEmail: 'sender@example.com',
        reason: ContactReason.bug,
        source: ContactSource.messageActions,
        userNote: List.filled(3000, 'n').join(),
        content: List.filled(5000, 'c').join(),
        imageUrl: List.filled(2000, 'u').join(),
        logs: List.filled(25000, 'l').join(),
        logsIncluded: true,
        appVersion: List.filled(100, 'v').join(),
        platform: List.filled(100, 'p').join(),
        osVersion: List.filled(300, 'o').join(),
        locale: List.filled(100, 'a').join(),
        deviceId: List.filled(100, 'd').join(),
        sessionId: List.filled(100, 's').join(),
        modelId: 'provider/${List.filled(300, 'm').join()}',
        messageRole: List.filled(100, 'r').join(),
        messageStatus: List.filled(100, 's').join(),
      ).toSupportRequestFields();

      expect(
        payload.keys,
        unorderedEquals(['subject', 'message', 'replyEmail', 'context']),
      );
      expect((payload['subject'] as String).length, lessThanOrEqualTo(240));
      expect((payload['message'] as String).length, lessThanOrEqualTo(30000));
    });

    test('carries bounded join context with the reply address', () {
      final payload = DeveloperContactPayload.build(
        replyEmail: 'sender@example.com',
        reason: ContactReason.bug,
        source: ContactSource.settings,
        platform: 'android${List.filled(100, 'p').join()}',
        osVersion: 'Android 16${List.filled(300, 'o').join()}',
        locale: 'hr-HR${List.filled(100, 'l').join()}',
        deviceId:
            '123e4567-e89b-42d3-a456-426614174000'
            '${List.filled(100, 'd').join()}',
        sessionId: 'mabc123${List.filled(100, 's').join()}',
      );

      expect(
        payload.platform,
        hasLength(DeveloperContactPayload.maxVersionCharacters),
      );
      expect(
        payload.osVersion,
        hasLength(DeveloperContactPayload.maxMetadataCharacters),
      );
      expect(
        payload.locale,
        hasLength(DeveloperContactPayload.maxVersionCharacters),
      );
      expect(
        payload.deviceId,
        hasLength(DeveloperContactPayload.maxVersionCharacters),
      );
      expect(
        payload.sessionId,
        hasLength(DeveloperContactPayload.maxVersionCharacters),
      );

      final fields = payload.toSupportRequestFields();
      // The Worker accepts these four top-level fields for native support.
      expect(fields.keys.toSet(), {
        'subject',
        'message',
        'replyEmail',
        'context',
      });
      expect((fields['context'] as Map<String, dynamic>).keys.toSet(), {
        'device_id',
        'session_id',
        'platform',
        'os_version',
        'reason',
      });
      // The Worker allows 32 UTF-16 units for locale; this one exceeds it.
      expect(
        (fields['context'] as Map<String, dynamic>),
        isNot(contains('locale')),
      );
      expect(fields['subject'], isNot(endsWith('· ?')));
      final message = fields['message'] as String;
      expect(message, contains('Platform: ${payload.platform}'));
      expect(message, contains('OS version: ${payload.osVersion}'));
      expect(message, contains('Locale: ${payload.locale}'));
      expect(message, contains('Device ID: ${payload.deviceId}'));
      expect(message, contains('Session ID: ${payload.sessionId}'));
    });

    test('omits logs and empty optionals from the email body', () {
      final fields = DeveloperContactPayload.build(
        replyEmail: 'sender@example.com',
        reason: ContactReason.other,
        source: ContactSource.settings,
        userNote: '   ',
        content: '   ',
        imageUrl: '',
        logs: 'some logs that should be ignored',
        logsIncluded: false,
      ).toSupportRequestFields();

      final message = fields['message'] as String;
      expect(message, isNot(contains('User note:')));
      expect(message, isNot(contains('--- REPORTED MESSAGE')));
      expect(message, isNot(contains('Image URL:')));
      expect(message, isNot(contains('--- LOGS')));
      expect(message, contains('Reason: other'));
    });
  });

  group('DeveloperContactRepository', () {
    test(
      'posts the exact reply-enabled payload to the support boundary',
      () async {
        RequestOptions? captured;
        final dio = Dio();
        dio.interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) {
              captured = options;
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: const {'ok': true},
                ),
              );
            },
          ),
        );
        final repository = DeveloperContactRepository(
          analytics: _FakeAnalyticsService(),
          dio: dio,
        );

        await repository.submit(
          replyEmail: 'sender@example.com',
          reason: ContactReason.question,
          source: ContactSource.settings,
          includeLogs: false,
          userNote: 'How does this work?',
        );

        expect(captured?.uri.toString(), ApiConstants.supportEndpoint);
        expect(captured?.headers['X-Unbound-Support-Channel'], 'native');
        expect(captured?.headers, isNot(contains('Origin')));
        expect(captured?.headers, isNot(contains('Referer')));
        final data = captured?.data as Map<String, dynamic>;
        expect(
          data.keys,
          unorderedEquals(['subject', 'message', 'replyEmail', 'context']),
        );
        expect(data, isNot(contains('access_key')));
        expect(data['message'], contains('Reason: question'));
      },
    );

    test(
      'attaches the redacted diagnostic tail verbatim when included',
      () async {
        // The reader is getLogContent(), whose output is redacted at write
        // time and again on read — the SAME contract as the full log export.
        // The repository must NOT strip messages on top of that: the
        // metadata-only projection made field reports undiagnosable
        // (chatapp-ax2y).
        final sent = <Map<String, dynamic>>[];
        final repository = DeveloperContactRepository(
          analytics: _FakeAnalyticsService(),
          locale: 'hr-HR',
          sessionIdProvider: () => 'mabc123',
          logReader: () async =>
              '[2026-07-19 12:00:00.000] ERROR   [API] request failed '
              '(errorType=StateError)\n'
              '[2026-07-19 12:00:01.000] INFO    Sync: Push complete - '
              'pushed: 2, failed: 0',
          sendOverride: (fields) async {
            sent.add(fields);
          },
        );

        await repository.submit(
          replyEmail: 'sender@example.com',
          reason: ContactReason.bug,
          source: ContactSource.settings,
          includeLogs: true,
          userNote: ' It crashed ',
        );

        expect(sent, hasLength(1));
        final message = sent.single['message'] as String;
        expect(message, contains('Reason: bug'));
        expect(message, contains('Source: settings'));
        expect(message, contains('User note: It crashed'));
        // Full log lines survive — timestamp, level, and the message text.
        expect(
          message,
          contains('ERROR   [API] request failed (errorType=StateError)'),
        );
        expect(message, contains('Sync: Push complete - pushed: 2, failed: 0'));
        expect(
          message,
          contains('Device ID: 123e4567-e89b-42d3-a456-426614174000'),
        );
        expect(message, contains('Session ID: mabc123'));
        expect(message, isNot(contains('User ID:')));
        expect(message, contains('App version: 1.2.3+4'));
        expect(message, contains('Platform: android'));
        expect(message, contains('OS version: Android 16'));
        expect(message, contains('Locale: hr-HR'));
        expect(sent.single['subject'], isNot(endsWith('· ?')));
        // The Worker validates exactly these four top-level native fields.
        expect(sent.single.keys.toSet(), {
          'subject',
          'message',
          'replyEmail',
          'context',
        });
        expect((sent.single['context'] as Map<String, dynamic>).keys.toSet(), {
          'device_id',
          'session_id',
          'app_version',
          'platform',
          'os_version',
          'locale',
          'reason',
        });
        expect(message, contains('--- LOGS'));
      },
    );

    for (final (diagnostics, logText) in [
      (true, false),
      (true, true),
      (false, false),
    ]) {
      test('diagnostics=$diagnostics, log text=$logText send only what was '
          'chosen', () async {
        final sent = <Map<String, dynamic>>[];
        final repository = DeveloperContactRepository(
          analytics: _FakeAnalyticsService(),
          logReader: () async => _logTail,
          sendOverride: (fields) async => sent.add(fields),
        );

        await repository.submit(
          replyEmail: 'sender@example.com',
          reason: ContactReason.bug,
          source: ContactSource.settings,
          includeDiagnostics: diagnostics,
          includeLogs: logText,
        );

        final message = sent.single['message'] as String;
        final diagnosticsAt = message.indexOf('--- DIAGNOSTICS ---');
        final logsAt = message.indexOf('--- LOGS');
        expect(diagnosticsAt >= 0, diagnostics);
        expect(logsAt >= 0, logText);
        // Outside the log text section no log message text is sent, only
        // the metadata projection (time, level, error type).
        final withoutLogText = logText ? message.substring(0, logsAt) : message;
        expect(withoutLogText, isNot(contains('request failed')));
        expect(withoutLogText, isNot(contains('Push complete')));
        if (diagnostics) {
          expect(logsAt == -1 || diagnosticsAt < logsAt, isTrue);
          expect(
            withoutLogText.substring(diagnosticsAt),
            contains(AppLogger.projectSupportLogMetadata(_logTail)),
          );
          expect(withoutLogText, contains('2026-07-19 12:00:00.000'));
        }
        if (logText) {
          expect(message.substring(logsAt), contains(_logTail));
        }
      });
    }

    test('diagnostics and log text together stay inside the log budget', () {
      final message =
          DeveloperContactPayload.build(
                replyEmail: 'sender@example.com',
                reason: ContactReason.bug,
                source: ContactSource.settings,
                diagnostics: List.filled(25000, 'x').join(),
                diagnosticsIncluded: true,
                logs: List.filled(25000, 'z').join(),
                logsIncluded: true,
              ).toSupportRequestFields()['message']
              as String;

      expect(
        'x'.allMatches(message.split('--- DIAGNOSTICS ---').last).length +
            'z'.allMatches(message.split('--- LOGS').last).length,
        DeveloperContactPayload.maxLogCharactersEmail,
      );
    });

    test('does not read or attach logs when excluded', () async {
      final sent = <Map<String, dynamic>>[];
      var logReaderCalled = false;
      final repository = DeveloperContactRepository(
        analytics: _FakeAnalyticsService(),
        logReader: () async {
          logReaderCalled = true;
          return 'should not be read';
        },
        sendOverride: (fields) async {
          sent.add(fields);
        },
      );

      await repository.submit(
        replyEmail: 'sender@example.com',
        reason: ContactReason.featureRequest,
        source: ContactSource.settings,
        includeLogs: false,
        userNote: 'Please add dark mode',
      );

      expect(logReaderCalled, isFalse);
      final message = sent.single['message'] as String;
      expect(message, isNot(contains('--- LOGS')));
      expect(message, contains('User note: Please add dark mode'));
    });

    test('telemetry opt-out omits support join identifiers', () async {
      final sent = <Map<String, dynamic>>[];
      final repository = DeveloperContactRepository(
        analytics: _FakeAnalyticsService(enabled: false),
        locale: 'hr-HR',
        sessionIdProvider: () => 'mabc123',
        sendOverride: (fields) async => sent.add(fields),
      );

      await repository.submit(
        replyEmail: 'sender@example.com',
        reason: ContactReason.bug,
        source: ContactSource.settings,
        includeLogs: false,
      );

      final message = sent.single['message'] as String;
      expect(message, isNot(contains('Device ID:')));
      expect(message, isNot(contains('Session ID:')));
      final context = sent.single['context'] as Map<String, dynamic>;
      expect(context, isNot(contains('device_id')));
      expect(context, isNot(contains('session_id')));
    });

    test('Dio timeout leaves the submission outcome unknown', () async {
      final dio = Dio();
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            handler.reject(
              DioException(
                requestOptions: options,
                type: DioExceptionType.receiveTimeout,
              ),
            );
          },
        ),
      );
      final repository = DeveloperContactRepository(
        analytics: _FakeAnalyticsService(),
        dio: dio,
      );

      await expectLater(
        _submit(repository),
        throwsA(
          isA<DeveloperContactSubmissionException>()
              .having(
                (error) => error.code,
                'code',
                'submission_outcome_unknown',
              )
              .having(
                (error) => error.errorCode,
                'errorCode',
                AppErrorCode.supportSubmissionOutcomeUnknown,
              ),
        ),
      );
    });

    test('Dio badResponse is a confirmed processor rejection', () async {
      final dio = Dio();
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            handler.reject(
              DioException(
                requestOptions: options,
                response: Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 503,
                ),
                type: DioExceptionType.badResponse,
              ),
            );
          },
        ),
      );
      final repository = DeveloperContactRepository(
        analytics: _FakeAnalyticsService(),
        dio: dio,
      );

      await expectLater(
        _submit(repository),
        throwsA(
          isA<DeveloperContactSubmissionException>()
              .having((error) => error.code, 'code', 'processor_rejected')
              .having(
                (error) => error.errorCode,
                'errorCode',
                AppErrorCode.supportProcessorRejected,
              ),
        ),
      );
    });

    test('processor contract rejection remains confirmed', () async {
      final dio = Dio();
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: const {'ok': false},
              ),
            );
          },
        ),
      );
      final repository = DeveloperContactRepository(
        analytics: _FakeAnalyticsService(),
        dio: dio,
      );

      await expectLater(
        _submit(repository),
        throwsA(
          isA<DeveloperContactSubmissionException>().having(
            (error) => error.code,
            'code',
            'processor_rejected',
          ),
        ),
      );
    });

    test('throwing test seam leaves the submission outcome unknown', () async {
      final repository = DeveloperContactRepository(
        analytics: _FakeAnalyticsService(),
        sendOverride: (_) => throw TimeoutException('test seam timed out'),
      );

      await expectLater(
        _submit(repository),
        throwsA(
          isA<DeveloperContactSubmissionException>().having(
            (error) => error.code,
            'code',
            'submission_outcome_unknown',
          ),
        ),
      );
    });
  });

  test('support context matches the Worker key list and limits', () {
    final worker = File('website/worker/index.ts').readAsStringSync();
    final keyBlock = RegExp(
      r'const NATIVE_CONTEXT_KEYS = \[([\s\S]*?)\] as const;',
    ).firstMatch(worker)!.group(1)!;
    final workerKeys = RegExp(
      r"'([^']+)'",
    ).allMatches(keyBlock).map((match) => match.group(1)!).toSet();
    final limitsBlock = RegExp(
      r'const limits: Record<NativeContextKey, number> = \{([\s\S]*?)\};',
    ).firstMatch(worker)!.group(1)!;
    final workerLimits = {
      for (final match in RegExp(r'(\w+): (\d+)').allMatches(limitsBlock))
        match.group(1)!: int.parse(match.group(2)!),
    };
    expect(
      DeveloperContactPayload.supportContextLimits.keys.toSet(),
      workerKeys,
    );
    expect(DeveloperContactPayload.supportContextLimits, workerLimits);
  });

  test('support context omits invalid metadata and never adds user text', () {
    final fields = DeveloperContactPayload(
      replyEmail: 'sender@example.com',
      reason: ContactReason.bug,
      source: ContactSource.settings,
      contentTruncated: false,
      logsIncluded: false,
      logsTruncated: false,
      userNote: 'private note',
      contentExcerpt: 'private prompt',
      platform: 'android',
      locale: 'x' * 33,
      provider: 'bad\nprovider',
      modelId: 'm' * 201,
      messageRole: 'assistant',
    ).toSupportRequestFields();
    expect(fields['context'], {
      'reason': 'bug',
      'platform': 'android',
      'message_role': 'assistant',
    });
    expect((fields['message'] as String), contains('private note'));
  });

  test('support context sends every allowed metadata field', () {
    final fields = DeveloperContactPayload.build(
      replyEmail: 'sender@example.com',
      reason: ContactReason.bug,
      source: ContactSource.messageActions,
      appVersion: '1.2.3+4',
      platform: 'android',
      osVersion: 'Android 16',
      locale: 'hr-HR',
      deviceId: 'device-123',
      sessionId: 'session-456',
      modelId: 'openai/gpt-5',
      messageRole: 'assistant',
      messageStatus: 'sent',
      userNote: 'private note',
      content: 'private prompt',
    ).toSupportRequestFields();
    expect(fields.keys.toSet(), {
      'replyEmail',
      'subject',
      'message',
      'context',
    });
    expect(fields['context'], {
      'device_id': 'device-123',
      'session_id': 'session-456',
      'app_version': '1.2.3+4',
      'platform': 'android',
      'os_version': 'Android 16',
      'locale': 'hr-HR',
      'reason': 'bug',
      'provider': 'openai',
      'model_id': 'openai/gpt-5',
      'message_role': 'assistant',
      'message_status': 'sent',
    });
  });

  testWidgets('diagnostics and log text each require explicit opt-in', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(body: ContactDeveloperSheet()),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester.widget<TextFormField>(find.byType(TextFormField)).controller!.text,
      isEmpty,
    );

    expect(find.byType(Checkbox), findsNWidgets(2));
    for (final index in [0, 1]) {
      final toggle = find.byType(Checkbox).at(index);
      expect(tester.widget<Checkbox>(toggle).value, isFalse);

      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pump();
      expect(tester.widget<Checkbox>(toggle).value, isTrue);
    }
  });

  testWidgets('contact email prefills from the account without sync', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          currentUserProvider.overrideWithValue(
            const User(
              id: 'account',
              appMetadata: {},
              userMetadata: {},
              aud: 'authenticated',
              createdAt: '2026-09-28T00:00:00Z',
              email: 'reader@example.com',
            ),
          ),
        ],
        child: const Scaffold(body: ContactDeveloperSheet()),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester.widget<TextFormField>(find.byType(TextFormField)).controller!.text,
      'reader@example.com',
    );
  });
}

const _logTail =
    '[2026-07-19 12:00:00.000] ERROR   [API] request failed '
    '(errorType=StateError)\n'
    '[2026-07-19 12:00:01.000] INFO    Sync: Push complete - '
    'pushed: 2, failed: 0';

Future<void> _submit(DeveloperContactRepository repository) =>
    repository.submit(
      replyEmail: 'sender@example.com',
      reason: ContactReason.bug,
      source: ContactSource.settings,
      includeLogs: false,
      userNote: 'test',
    );

class _FakeAnalyticsService extends AnalyticsService {
  _FakeAnalyticsService({this.enabled = true});

  final bool enabled;

  @override
  bool get isEnabled => enabled;

  @override
  String? get deviceId => '123e4567-e89b-42d3-a456-426614174000';

  @override
  String? get appVersion => '1.2.3+4';

  @override
  String? get osVersion => 'Android 16';

  @override
  String get platform => 'android';
}

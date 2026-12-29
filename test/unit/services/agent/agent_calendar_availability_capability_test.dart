// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_read_client.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';

void main() {
  group('AgentFindCalendarAvailabilityCapability', () {
    late AppDatabase db;
    late ConnectorMetadataRepository metadataRepository;
    late _FakeCalendarReadClient calendarReadClient;
    late AgentRunRepository runRepository;
    late AgentPermissionService permissionService;
    late AgentCapabilityKernel kernel;
    late AgentRun run;

    setUp(() async {
      db = createTestDatabase();
      metadataRepository = ConnectorMetadataRepository(db);
      calendarReadClient = _FakeCalendarReadClient();
      runRepository = AgentRunRepository(db);
      permissionService = AgentPermissionService(runRepository);
      kernel = AgentCapabilityKernel(
        [
          AgentFindCalendarAvailabilityCapability(
            metadataRepository: metadataRepository,
            calendarReadClient: calendarReadClient,
          ),
        ],
        runRepository: runRepository,
        permissionService: permissionService,
      );
      run = await runRepository.createRun(query: 'test', title: 'test');
    });

    tearDown(() async {
      await db.close();
    });

    Future<void> grantMetadataRead() {
      return permissionService.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.connectorMetadataRead,
      );
    }

    test(
      'definition uses metadata read permission and availability schema',
      () {
        final definition = kernel.definitions.single;
        final tool = kernel.toolDefinitions.single['function'] as Map;
        final parameters = tool['parameters'] as Map;
        final properties = parameters['properties'] as Map;

        expect(definition.name, 'agent_connector_find_calendar_availability');
        expect(
          definition.requiredPermissionCategory,
          AgentPermissionCategory.connectorMetadataRead,
        );
        expect(parameters['required'], [
          'start_time',
          'end_time',
          'duration_minutes',
        ]);
        expect(
          properties.keys,
          containsAll([
            'timezone',
            'prefer_working_hours',
            'working_hours_start',
            'working_hours_end',
            'calendar_id_aliases',
            'attendee_calendar_aliases',
            'max_candidates',
            'step_minutes',
          ]),
        );
      },
    );

    test('returns candidate slots and bounded conflict summaries', () async {
      await grantMetadataRead();
      final account = await _seedCalendarAccount(metadataRepository);
      final primaryAlias = googleCalendarIdAlias('primary-calendar');
      final attendeeAlias = googleCalendarIdAlias('attendee-calendar');
      calendarReadClient.busyResult = GoogleCalendarBusyResult(
        hasMore: false,
        calendars: [
          GoogleCalendarSummary(
            providerCalendarId: 'primary-calendar',
            calendarIdAlias: primaryAlias,
            primary: true,
          ),
          GoogleCalendarSummary(
            providerCalendarId: 'attendee-calendar',
            calendarIdAlias: attendeeAlias,
            primary: false,
          ),
        ],
        intervals: [
          GoogleCalendarBusyInterval(
            calendarIdAlias: primaryAlias,
            startTime: DateTime.utc(2026, 6, 25, 8),
            endTime: DateTime.utc(2026, 6, 25, 9),
            isAllDay: false,
          ),
          GoogleCalendarBusyInterval(
            calendarIdAlias: attendeeAlias,
            startTime: DateTime.utc(2026, 6, 25, 8, 30),
            endTime: DateTime.utc(2026, 6, 25, 9, 30),
            isAllDay: false,
          ),
        ],
      );

      final result = await kernel.execute(
        _call(run, {
          'start_time': '2026-06-25T09:00:00+02:00',
          'end_time': '2026-06-25T18:00:00+02:00',
          'duration_minutes': 30,
          'timezone': '+02:00',
          'working_hours_start': '09:00',
          'working_hours_end': '17:00',
          'calendar_id_aliases': [primaryAlias],
          'attendee_calendar_aliases': [attendeeAlias],
          'account_id': account.id,
          'max_candidates': 3,
          'step_minutes': 30,
        }),
      );

      expect(result.hasError, isFalse);
      expect(calendarReadClient.busyRequests, hasLength(1));
      expect(
        calendarReadClient.busyRequests.single.startTime,
        DateTime.utc(2026, 6, 25, 7),
      );
      expect(
        calendarReadClient.busyRequests.single.endTime,
        DateTime.utc(2026, 6, 25, 16),
      );
      expect(calendarReadClient.busyRequests.single.calendarIdAliases, {
        primaryAlias,
        attendeeAlias,
      });

      expect(
        result.data['provider'],
        ConnectorProviderType.googleCalendar.storageValue,
      );
      expect(result.data['duration_minutes'], 30);
      expect(result.data['timezone'], '+02:00');
      expect(result.data['working_hours_applied'], isTrue);
      expect(result.data['calendar_count'], 2);
      expect(result.data['busy_interval_count'], 2);
      expect(result.data['conflict_count'], 1);
      expect(result.data['candidate_count'], 3);
      final candidates = (result.data['candidate_slots'] as List).cast<Map>();
      expect(candidates.first['start_time'], '2026-06-25T07:00:00.000Z');
      expect(candidates[1]['start_time'], '2026-06-25T07:30:00.000Z');
      expect(candidates[2]['start_time'], '2026-06-25T09:30:00.000Z');
      final conflicts = (result.data['conflicts'] as List).cast<Map>();
      expect(conflicts.single['event_count'], 2);
      expect(conflicts.single['calendar_count'], 2);
      expect(
        conflicts.single['calendar_id_aliases'],
        containsAll([attendeeAlias, primaryAlias]),
      );

      final encoded = jsonEncode(result.data);
      expect(encoded, isNot(contains('primary-calendar')));
      expect(encoded, isNot(contains('attendee-calendar')));
    });

    test('all-day busy intervals can produce no availability', () async {
      await grantMetadataRead();
      await _seedCalendarAccount(metadataRepository);
      final alias = googleCalendarIdAlias('primary-calendar');
      calendarReadClient.busyResult = GoogleCalendarBusyResult(
        hasMore: false,
        calendars: [
          GoogleCalendarSummary(
            providerCalendarId: 'primary-calendar',
            calendarIdAlias: alias,
            primary: true,
          ),
        ],
        intervals: [
          GoogleCalendarBusyInterval(
            calendarIdAlias: alias,
            startTime: DateTime.utc(2026, 6, 25),
            endTime: DateTime.utc(2026, 6, 26),
            isAllDay: true,
          ),
        ],
      );

      final result = await kernel.execute(
        _call(run, {
          'start_time': '2026-06-25',
          'end_time': '2026-06-26',
          'duration_minutes': 30,
          'prefer_working_hours': false,
        }),
      );

      expect(result.hasError, isFalse);
      expect(result.data['candidate_count'], 0);
      expect(result.data['conflict_count'], 1);
      final conflicts = (result.data['conflicts'] as List).cast<Map>();
      expect(conflicts.single['has_all_day'], isTrue);
    });

    test('validates date duration timezone and alias inputs', () async {
      await grantMetadataRead();
      await _seedCalendarAccount(metadataRepository);

      expect(
        (await kernel.execute(
          _call(run, {
            'start_time': '2026-02-30',
            'end_time': '2026-03-01',
            'duration_minutes': 30,
          }),
        )).error,
        'Invalid Calendar availability start_time.',
      );
      expect(
        (await kernel.execute(
          _call(run, {
            'start_time': '2026-06-25',
            'end_time': '2026-06-25',
            'duration_minutes': 30,
          }),
        )).error,
        'Invalid Calendar availability date range.',
      );
      expect(
        (await kernel.execute(
          _call(run, {
            'start_time': '2026-06-25',
            'end_time': '2026-06-26',
            'duration_minutes': 0,
          }),
        )).error,
        contains(r'$.duration_minutes must be >= 1'),
      );
      expect(
        (await kernel.execute(
          _call(run, {
            'start_time': '2026-06-25',
            'end_time': '2026-06-26',
            'duration_minutes': 30,
            'timezone': 'bad zone',
          }),
        )).error,
        'Invalid Calendar availability timezone.',
      );
      expect(
        (await kernel.execute(
          _call(run, {
            'start_time': '2026-06-25',
            'end_time': '2026-06-26',
            'duration_minutes': 30,
            'calendar_id_aliases': ['primary'],
          }),
        )).error,
        'Invalid Calendar availability calendar aliases.',
      );
    });

    test(
      'does not persist or log availability slot details in audit',
      () async {
        final logLines = <String>[];
        AppLogger.instance.installSessionSink(logLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await grantMetadataRead();
        await _seedCalendarAccount(metadataRepository);
        final alias = googleCalendarIdAlias('audit-calendar-secret');
        calendarReadClient.busyResult = GoogleCalendarBusyResult(
          hasMore: false,
          calendars: [
            GoogleCalendarSummary(
              providerCalendarId: 'audit-calendar-secret',
              calendarIdAlias: alias,
              primary: false,
            ),
          ],
          intervals: [
            GoogleCalendarBusyInterval(
              calendarIdAlias: alias,
              startTime: DateTime.utc(2026, 6, 25, 8),
              endTime: DateTime.utc(2026, 6, 25, 9),
              isAllDay: false,
            ),
          ],
        );

        final result = await kernel.execute(
          _call(run, {
            'start_time': '2026-06-25',
            'end_time': '2026-06-26',
            'duration_minutes': 30,
            'prefer_working_hours': false,
          }),
        );

        expect(result.hasError, isFalse);
        final steps = await runRepository.getSteps(run.id);
        final persisted = jsonEncode({
          'input': steps.single.inputJson,
          'output': steps.single.outputJson,
          'error': steps.single.errorMessage,
        });
        final logs = logLines.join('\n');

        for (final sensitive in const [
          'audit-calendar-secret',
          '2026-06-25T09:00:00.000Z',
        ]) {
          expect(persisted, isNot(contains(sensitive)));
          expect(logs, isNot(contains(sensitive)));
        }
        expect(persisted, contains('candidate_count'));
        expect(persisted, contains('conflict_count'));
        expect(persisted, contains('busy_interval_count'));
      },
    );

    test('returns sanitized provider errors', () async {
      await grantMetadataRead();
      await _seedCalendarAccount(metadataRepository);
      calendarReadClient.exception = const ConnectorMetadataSyncException(
        ConnectorMetadataSyncErrorType.scopeMissing,
      );

      final result = await kernel.execute(
        _call(run, {
          'start_time': '2026-06-25',
          'end_time': '2026-06-26',
          'duration_minutes': 30,
        }),
      );

      expect(result.hasError, isTrue);
      expect(result.data['status'], 'failed');
      expect(result.data['error_type'], 'scope_missing');
    });
  });
}

AgentCapabilityCall _call(AgentRun run, Map<String, dynamic> arguments) {
  return AgentCapabilityCall(
    run: run,
    name: 'agent_connector_find_calendar_availability',
    arguments: arguments,
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: const {
        'agent_connector_find_calendar_availability',
      },
    ),
  );
}

Future<ConnectorAccount> _seedCalendarAccount(
  ConnectorMetadataRepository repository, {
  List<String> grantedScopes = const [
    google_calendar.CalendarApi.calendarEventsReadonlyScope,
  ],
}) {
  return repository.upsertAccount(
    accountUuid: 'calendar-account-local',
    provider: ConnectorProviderType.googleCalendar.storageValue,
    providerAccountIdHash: 'calendar_account_hash',
    displayName: 'Calendar Account',
    grantedScopes: grantedScopes,
  );
}

class _FakeCalendarReadClient implements GoogleCalendarReadClient {
  final busyRequests = <GoogleCalendarBusyRequest>[];
  GoogleCalendarBusyResult busyResult = const GoogleCalendarBusyResult(
    calendars: [],
    intervals: [],
    hasMore: false,
  );
  ConnectorMetadataSyncException? exception;

  @override
  Future<GoogleCalendarReadResult> listEvents(
    GoogleCalendarReadRequest request,
  ) {
    throw StateError('Event listing not expected');
  }

  @override
  Future<GoogleCalendarBusyResult> listBusy(
    GoogleCalendarBusyRequest request,
  ) async {
    busyRequests.add(request);
    final pendingException = exception;
    if (pendingException != null) throw pendingException;
    return busyResult;
  }
}

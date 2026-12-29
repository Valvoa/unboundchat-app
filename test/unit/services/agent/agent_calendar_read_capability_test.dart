// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_read_client.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_item_upserter.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';

void main() {
  group('AgentListCalendarEventsCapability', () {
    late AppDatabase db;
    late ConnectorMetadataRepository metadataRepository;
    late ConnectorMetadataItemUpserter metadataItemUpserter;
    late _FakeCalendarReadClient calendarReadClient;
    late AgentRunRepository runRepository;
    late AgentPermissionService permissionService;
    late AgentCapabilityKernel kernel;
    late AgentRun run;

    setUp(() async {
      db = createTestDatabase();
      metadataRepository = ConnectorMetadataRepository(db);
      metadataItemUpserter = ConnectorMetadataItemUpserter(
        metadataRepository: metadataRepository,
        now: () => DateTime.utc(2026, 6, 25, 12),
      );
      calendarReadClient = _FakeCalendarReadClient();
      runRepository = AgentRunRepository(db);
      permissionService = AgentPermissionService(runRepository);
      kernel = AgentCapabilityKernel(
        [
          AgentListCalendarEventsCapability(
            metadataRepository: metadataRepository,
            metadataItemUpserter: metadataItemUpserter,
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
      'definition uses connector metadata read permission and date schema',
      () {
        final definition = kernel.definitions.single;
        final tool = kernel.toolDefinitions.single['function'] as Map;
        final parameters = tool['parameters'] as Map;
        final properties = parameters['properties'] as Map;

        expect(definition.name, 'agent_connector_list_calendar_events');
        expect(
          definition.requiredPermissionCategory,
          AgentPermissionCategory.connectorMetadataRead,
        );
        expect(tool['name'], definition.name);
        expect(parameters['required'], ['start_time', 'end_time']);
        expect(
          properties.keys,
          containsAll([
            'start_time',
            'end_time',
            'account_id',
            'calendar_id_alias',
            'max_results',
          ]),
        );
        expect((properties['max_results'] as Map)['maximum'], 50);
      },
    );

    test('lists events and returns local event handles only', () async {
      await grantMetadataRead();
      final account = await _seedCalendarAccount(metadataRepository);
      final calendarAlias = googleCalendarIdAlias('raw-calendar-secret-1');
      calendarReadClient.result = GoogleCalendarReadResult(
        hasMore: false,
        calendars: [
          GoogleCalendarSummary(
            providerCalendarId: 'raw-calendar-secret-1',
            calendarIdAlias: calendarAlias,
            primary: true,
            timeZone: 'Europe/Warsaw',
          ),
        ],
        events: [
          GoogleCalendarEventMetadata(
            providerEventId: 'raw-event-secret-1',
            providerCalendarId: 'raw-calendar-secret-1',
            calendarIdAlias: calendarAlias,
            title: 'Private Planning Title',
            snippet: 'Private Planning Title',
            startTime: DateTime.utc(2026, 6, 25, 7),
            endTime: DateTime.utc(2026, 6, 25, 7, 30),
            isAllDay: false,
            timeZone: 'Europe/Warsaw',
            locationSummary: 'Private Location',
            attendeeCount: 3,
            updatedAt: DateTime.utc(2026, 6, 24, 12),
          ),
        ],
      );

      final result = await kernel.execute(
        _call(run, {
          'start_time': '2026-06-25T09:00:00+02:00',
          'end_time': '2026-06-26',
          'account_id': account.id,
          'calendar_id_alias': calendarAlias,
          'max_results': 10,
        }),
      );

      expect(result.hasError, isFalse);
      expect(calendarReadClient.requests, hasLength(1));
      expect(
        calendarReadClient.requests.single.startTime,
        DateTime.utc(2026, 6, 25, 7),
      );
      expect(
        calendarReadClient.requests.single.endTime,
        DateTime.utc(2026, 6, 26),
      );
      expect(calendarReadClient.requests.single.maxResults, 11);
      expect(calendarReadClient.requests.single.calendarIdAlias, calendarAlias);

      expect(
        result.data['provider'],
        ConnectorProviderType.googleCalendar.storageValue,
      );
      expect(result.data['returned_count'], 1);
      expect(result.data['event_count'], 1);
      expect(result.data['calendar_count'], 1);
      expect(result.data['has_more'], isFalse);
      final calendars = (result.data['calendars'] as List).cast<Map>();
      expect(calendars.single['calendar_id_alias'], calendarAlias);
      expect(calendars.single['primary'], isTrue);
      expect(calendars.single, isNot(contains('provider_calendar_id')));
      final events = (result.data['results'] as List).cast<Map>();
      expect(events.single['account_id'], account.id);
      expect(events.single['item_uuid'], isA<String>());
      expect(events.single['event_item_uuid'], events.single['item_uuid']);
      expect(events.single['kind'], ConnectorItemKind.event.storageValue);
      expect(events.single['calendar_id_alias'], calendarAlias);
      expect(events.single['title'], 'Private Planning Title');
      expect(events.single['location_summary'], 'Private Location');
      expect(events.single['attendee_count'], 3);
      expect(events.single['start_time'], '2026-06-25T07:00:00.000Z');
      expect(events.single['end_time'], '2026-06-25T07:30:00.000Z');
      expect(events.single, isNot(contains('provider_event_id')));

      final encoded = jsonEncode(result.data);
      expect(encoded, isNot(contains('raw-event-secret-1')));
      expect(encoded, isNot(contains('raw-calendar-secret-1')));

      final stored = await metadataRepository.listItems(
        accountId: account.id,
        itemType: ConnectorItemKind.event.storageValue,
      );
      expect(stored, hasLength(1));
      final storedMetadata = jsonDecode(stored.single.metadata!) as Map;
      expect(stored.single.providerItemId, 'raw-event-secret-1');
      expect(stored.single.parentProviderItemId, 'raw-calendar-secret-1');
      expect(storedMetadata['calendarIdAlias'], calendarAlias);
      expect(storedMetadata['attendeeCount'], 3);
      expect(jsonEncode(storedMetadata), isNot(contains('attendee@example')));
      expect(jsonEncode(storedMetadata), isNot(contains('description')));
    });

    test('validates date range account and calendar alias inputs', () async {
      await grantMetadataRead();
      await _seedCalendarAccount(metadataRepository);

      expect(
        (await kernel.execute(
          _call(run, {'start_time': '2026-02-30', 'end_time': '2026-03-01'}),
        )).error,
        'Invalid Calendar event start_time.',
      );
      expect(
        (await kernel.execute(
          _call(run, {'start_time': '2026-06-26', 'end_time': '2026-06-25'}),
        )).error,
        'Invalid Calendar event date range.',
      );
      expect(
        (await kernel.execute(
          _call(run, {'start_time': '2026-06-01', 'end_time': '2026-07-10'}),
        )).error,
        'Calendar event date range is too large.',
      );
      expect(
        (await kernel.execute(
          _call(run, {
            'start_time': '2026-06-25',
            'end_time': '2026-06-26',
            'calendar_id_alias': 'primary',
          }),
        )).error,
        'Invalid Calendar calendar_id_alias.',
      );
      expect(
        (await kernel.execute(
          _call(run, {
            'start_time': '2026-06-25',
            'end_time': '2026-06-26',
            'calendar_id_alias': 42,
          }),
        )).error,
        contains(r'$.calendar_id_alias must be string'),
      );
      expect(
        (await kernel.execute(
          _call(run, {
            'start_time': '2026-06-25',
            'end_time': '2026-06-26',
            'account_id': 0,
          }),
        )).error,
        contains(r'$.account_id must be >= 1'),
      );
    });

    test('returns no-account failure without provider calls', () async {
      await grantMetadataRead();

      final result = await kernel.execute(
        _call(run, {'start_time': '2026-06-25', 'end_time': '2026-06-26'}),
      );

      expect(result.hasError, isTrue);
      expect(result.error, 'No connected Google Calendar account found.');
      // Structured connector-auth fields drive the Connect Google recovery
      // card and correct taxonomy classification (blockedLogin, not
      // missingInput from the "not found" message heuristic).
      expect(result.data['error_type'], 'not_connected');
      expect(result.data['provider_family'], 'calendar');
      expect(result.data['missing_scope_class'], 'read');
      expect(result.data['failure_category'], 'blocked_login');
      expect(calendarReadClient.requests, isEmpty);
    });

    test('does not persist or log Calendar event details in audit', () async {
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await grantMetadataRead();
      await _seedCalendarAccount(metadataRepository);
      final calendarAlias = googleCalendarIdAlias('audit-calendar-secret');
      calendarReadClient.result = GoogleCalendarReadResult(
        hasMore: false,
        calendars: [
          GoogleCalendarSummary(
            providerCalendarId: 'audit-calendar-secret',
            calendarIdAlias: calendarAlias,
            primary: false,
          ),
        ],
        events: [
          GoogleCalendarEventMetadata(
            providerEventId: 'audit-event-secret',
            providerCalendarId: 'audit-calendar-secret',
            calendarIdAlias: calendarAlias,
            title: 'Audit Calendar Title',
            snippet: 'Audit Calendar Title',
            startTime: DateTime.utc(2026, 6, 25, 8),
            endTime: DateTime.utc(2026, 6, 25, 9),
            isAllDay: false,
            locationSummary: 'Audit Location',
            attendeeCount: 2,
          ),
        ],
      );

      final result = await kernel.execute(
        _call(run, {'start_time': '2026-06-25', 'end_time': '2026-06-26'}),
      );

      expect(result.hasError, isFalse);
      expect(jsonEncode(result.data), contains('Audit Calendar Title'));
      final steps = await runRepository.getSteps(run.id);
      expect(steps.single.status, AgentRunStepStatus.completed);
      final persisted = jsonEncode({
        'input': steps.single.inputJson,
        'output': steps.single.outputJson,
        'error': steps.single.errorMessage,
      });
      final logs = logLines.join('\n');

      for (final sensitive in const [
        'Audit Calendar Title',
        'Audit Location',
        'audit-event-secret',
        'audit-calendar-secret',
      ]) {
        expect(persisted, isNot(contains(sensitive)));
        expect(logs, isNot(contains(sensitive)));
      }
      expect(persisted, contains('calendar_count'));
      expect(persisted, contains('event_count'));
      expect(persisted, contains('returned_count'));
    });

    test('returns sanitized provider errors without event details', () async {
      await grantMetadataRead();
      await _seedCalendarAccount(metadataRepository);
      calendarReadClient.exception = const ConnectorMetadataSyncException(
        ConnectorMetadataSyncErrorType.scopeMissing,
      );

      final result = await kernel.execute(
        _call(run, {'start_time': '2026-06-25', 'end_time': '2026-06-26'}),
      );

      expect(result.hasError, isTrue);
      expect(result.data['status'], 'failed');
      expect(result.data['error_type'], 'scope_missing');
      expect(jsonEncode(result.data), isNot(contains('2026-06-25')));
    });
  });
}

AgentCapabilityCall _call(AgentRun run, Map<String, dynamic> arguments) {
  return AgentCapabilityCall(
    run: run,
    name: 'agent_connector_list_calendar_events',
    arguments: arguments,
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: const {'agent_connector_list_calendar_events'},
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
  final requests = <GoogleCalendarReadRequest>[];
  GoogleCalendarReadResult result = const GoogleCalendarReadResult(
    calendars: [],
    events: [],
    hasMore: false,
  );
  ConnectorMetadataSyncException? exception;

  @override
  Future<GoogleCalendarReadResult> listEvents(
    GoogleCalendarReadRequest request,
  ) async {
    requests.add(request);
    final pendingException = exception;
    if (pendingException != null) throw pendingException;
    return result;
  }

  @override
  Future<GoogleCalendarBusyResult> listBusy(GoogleCalendarBusyRequest request) {
    throw StateError('Busy lookup not expected');
  }
}

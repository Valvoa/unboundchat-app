// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:googleapis/people/v1.dart' as google_people;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_calendar_event_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/data/google/google_contact_recipient_resolver.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_read_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_write_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_contacts_search_client.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_item_upserter.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_database.dart';

void main() {
  group('Calendar and Contacts agent workflow scenarios', () {
    late _CalendarContactsScenarioContext context;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      context = _CalendarContactsScenarioContext.create();
    });

    tearDown(() async {
      await context.dispose();
    });

    test('agenda summary uses synthetic Calendar metadata handles', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final account = await context.seedCalendarAccount();
      final calendar = _calendarSummary();
      context.calendarReadClient.readResult = GoogleCalendarReadResult(
        calendars: [calendar],
        events: [
          _calendarEventMetadata(
            title: 'Scenario planning review',
            snippet: 'Synthetic agenda context.',
          ),
        ],
        hasMore: false,
      );
      final run = await context.createRun('Calendar agenda summary');
      await context.grant(run, AgentPermissionCategory.connectorMetadataRead);
      final listKernel = AgentCapabilityKernel(
        [
          AgentListCalendarEventsCapability(
            metadataRepository: context.metadataRepository,
            metadataItemUpserter: context.metadataItemUpserter,
            calendarReadClient: context.calendarReadClient,
          ),
        ],
        runRepository: context.runRepository,
        permissionService: context.permissionService,
      );

      final listed = await listKernel.execute(
        _call(run, 'agent_connector_list_calendar_events', {
          'account_id': account.id,
          'start_time': '2026-06-25T07:00:00Z',
          'end_time': '2026-06-25T12:00:00Z',
          'max_results': 10,
        }),
      );

      expect(listed.hasError, isFalse);
      expect(listed.data['returned_count'], 1);
      expect(listed.data['calendar_count'], 1);
      expect(jsonEncode(listed.data), isNot(contains(_rawCalendarEventId)));
      expect(jsonEncode(listed.data), isNot(contains(_rawCalendarId)));
      final event = (listed.data['results'] as List).cast<Map>().single;
      final eventItemUuid = event['event_item_uuid'] as String;

      await context.grant(run, AgentPermissionCategory.connectorMetadataRead);
      await context.grant(run, AgentPermissionCategory.workspaceArtifactWrite);
      final summaryKernel = AgentCapabilityKernel(
        [AgentCreateAgendaSummaryCapability(context.workspaceRepository)],
        runRepository: context.runRepository,
        permissionService: context.permissionService,
      );
      final summary = await summaryKernel.execute(
        _call(run, 'agent_workspace_create_agenda_summary', {
          'title': 'Scenario daily agenda',
          'overview': 'Derived agenda for the synthetic planning window.',
          'range_start': '2026-06-25T07:00:00Z',
          'range_end': '2026-06-25T12:00:00Z',
          'events': [
            {
              'title': 'Scenario planning review',
              'summary': 'Confirm owners and timing.',
              'start_time': event['start_time'],
              'end_time': event['end_time'],
              'attendee_count': event['attendee_count'],
              'source_event_id': eventItemUuid,
            },
          ],
          'follow_ups': [
            {'title': 'Send scenario recap', 'source_event_id': eventItemUuid},
          ],
          'source_event_ids': [eventItemUuid],
          'raw_provider_event_id': _rawCalendarEventId,
          'raw_event_description': _privateCalendarDescription,
        }),
      );

      expect(summary.hasError, isFalse);
      expect(summary.data['artifact_type'], 'agenda_summary');
      expect(summary.data['event_count'], 1);
      expect(summary.data['follow_up_count'], 1);
      final files = await context.workspaceRepository.getFiles(run.id);
      final artifact = files.singleWhere(
        (file) => file.fileName == 'agenda_summary.json',
      );
      expect(artifact.extractedText, contains('Scenario planning review'));
      expect(artifact.extractedText, contains(eventItemUuid));
      expect(artifact.extractedText, isNot(contains(_rawCalendarEventId)));
      expect(
        artifact.extractedText,
        isNot(contains(_privateCalendarDescription)),
      );
      await context.expectAuditAndLogsExclude(run, [
        _rawCalendarId,
        _rawCalendarEventId,
        _privateCalendarDescription,
      ], logs);
    });

    test(
      'availability finder returns slots and conflict counts only',
      () async {
        final account = await context.seedCalendarAccount();
        final primaryAlias = googleCalendarIdAlias(_rawCalendarId);
        final attendeeAlias = googleCalendarIdAlias(_rawAttendeeCalendarId);
        context.calendarReadClient.busyResult = GoogleCalendarBusyResult(
          calendars: [
            _calendarSummary(providerCalendarId: _rawCalendarId),
            _calendarSummary(
              providerCalendarId: _rawAttendeeCalendarId,
              primary: false,
            ),
          ],
          intervals: [
            GoogleCalendarBusyInterval(
              calendarIdAlias: primaryAlias,
              startTime: DateTime.utc(2026, 6, 25, 9, 30),
              endTime: DateTime.utc(2026, 6, 25, 10),
              isAllDay: false,
            ),
            GoogleCalendarBusyInterval(
              calendarIdAlias: attendeeAlias,
              startTime: DateTime.utc(2026, 6, 25, 9, 45),
              endTime: DateTime.utc(2026, 6, 25, 10, 15),
              isAllDay: false,
            ),
          ],
          hasMore: false,
        );
        final run = await context.createRun('Calendar availability');
        await context.grant(run, AgentPermissionCategory.connectorMetadataRead);
        final kernel = AgentCapabilityKernel(
          [
            AgentFindCalendarAvailabilityCapability(
              metadataRepository: context.metadataRepository,
              calendarReadClient: context.calendarReadClient,
            ),
          ],
          runRepository: context.runRepository,
          permissionService: context.permissionService,
        );

        final result = await kernel.execute(
          _call(run, 'agent_connector_find_calendar_availability', {
            'account_id': account.id,
            'start_time': '2026-06-25T09:00:00Z',
            'end_time': '2026-06-25T12:00:00Z',
            'duration_minutes': 30,
            'prefer_working_hours': false,
            'calendar_id_aliases': [primaryAlias],
            'attendee_calendar_aliases': [attendeeAlias],
            'step_minutes': 30,
            'max_candidates': 3,
            'max_conflicts': 5,
          }),
        );

        expect(result.hasError, isFalse);
        expect(context.calendarReadClient.busyRequests, hasLength(1));
        expect(
          context.calendarReadClient.busyRequests.single.calendarIdAliases,
          {primaryAlias, attendeeAlias},
        );
        expect(result.data['provider'], 'calendar');
        expect(result.data['calendar_count'], 2);
        expect(result.data['busy_interval_count'], 2);
        expect(result.data['conflict_count'], 1);
        expect(result.data['candidate_count'], 3);
        final candidates = (result.data['candidate_slots'] as List).cast<Map>();
        expect(candidates.first['start_time'], '2026-06-25T09:00:00.000Z');
        final conflicts = (result.data['conflicts'] as List).cast<Map>();
        expect(conflicts.single['event_count'], 2);
        expect(conflicts.single['calendar_count'], 2);
        final encoded = jsonEncode(result.data);
        expect(encoded, isNot(contains(_rawCalendarId)));
        expect(encoded, isNot(contains(_rawAttendeeCalendarId)));
        expect(encoded, isNot(contains(_privateCalendarDescription)));
      },
    );

    test(
      'event draft stays local and does not call Calendar write APIs',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await context.seedCalendarAccount();
        final run = await context.createRun('Calendar event draft');
        await context.grant(
          run,
          AgentPermissionCategory.workspaceArtifactWrite,
        );
        final kernel = AgentCapabilityKernel(
          [
            AgentCreateCalendarEventDraftCapability(
              context.workspaceRepository,
            ),
          ],
          runRepository: context.runRepository,
          permissionService: context.permissionService,
        );

        final result = await kernel.execute(
          _call(run, 'agent_workspace_create_calendar_event_draft', {
            'title': 'Scenario follow-up meeting',
            'start_time': '2026-06-25T11:00:00Z',
            'end_time': '2026-06-25T11:30:00Z',
            'timezone': 'UTC',
            'location': 'Scenario Room',
            'attendees': ['scenario.attendee@example.test'],
            'description': _privateCalendarDescription,
            'calendar_target_alias': googleCalendarIdAlias(_rawCalendarId),
            'source_event_id': 'calendar-event-local-source',
            'status': 'ready',
          }),
        );

        expect(result.hasError, isFalse);
        expect(result.data['artifact_type'], 'calendar_event_draft');
        expect(result.data['attendee_count'], 1);
        expect(result.data['duration_minutes'], 30);
        expect(context.writeClient.createCalls, 0);
        expect(context.writeClient.updateCalls, 0);
        expect(context.writeClient.deleteCalls, 0);
        final files = await context.workspaceRepository.getFiles(run.id);
        final artifact = files.singleWhere(
          (file) => file.fileName == 'calendar_event_draft.json',
        );
        expect(artifact.extractedText, contains('Scenario follow-up meeting'));
        expect(
          artifact.extractedText,
          contains('scenario.attendee@example.test'),
        );
        expect(artifact.extractedText, contains(_privateCalendarDescription));
        expect(artifact.extractedText, isNot(contains(_rawCalendarId)));
        await context.expectAuditAndLogsExclude(run, [
          _rawCalendarId,
          _privateCalendarDescription,
          'scenario.attendee@example.test',
        ], logs);
      },
    );

    test('Contacts ambiguity requires explicit recipient selection', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await context.seedContactsAccount();
      context.contactsSearchClient.result = GoogleContactsSearchResult(
        contacts: [
          _contact(
            providerContactId: _rawContactId1,
            displayName: 'Scenario Ada',
            emails: [
              'scenario.ada@example.test',
              'scenario.ada.work@example.test',
            ],
            phoneCount: 1,
          ),
          _contact(
            providerContactId: _rawContactId2,
            displayName: 'Scenario Team',
            emails: ['scenario.team@example.test'],
          ),
        ],
        hasMore: false,
      );
      final run = await context.createRun('Contacts recipient resolution');
      final kernel = AgentCapabilityKernel(
        [
          AgentResolveContactRecipientsCapability(
            GoogleContactRecipientResolver(
              metadataRepository: context.metadataRepository,
              metadataItemUpserter: context.metadataItemUpserter,
              contactsSearchClient: context.contactsSearchClient,
            ),
          ),
        ],
        runRepository: context.runRepository,
        permissionService: context.permissionService,
      );

      await context.grant(run, AgentPermissionCategory.connectorMetadataRead);
      final ambiguous = await kernel.execute(
        _call(run, 'agent_connector_resolve_recipients', {
          'query': 'scenario ada',
          'purpose': 'calendar_attendees',
          'max_results': 10,
        }),
      );

      expect(ambiguous.hasError, isFalse);
      expect(ambiguous.data['selection_required'], isTrue);
      expect(ambiguous.data['resolved_count'], 0);
      expect(
        ambiguous.data['selection_guidance'],
        contains('contact_item_uuid'),
      );
      final firstCandidate = (ambiguous.data['results'] as List)
          .cast<Map>()
          .first;
      expect(firstCandidate['contact_item_uuid'], isA<String>());
      expect(firstCandidate['email_aliases'], hasLength(2));
      expect(jsonEncode(ambiguous.data), isNot(contains(_rawContactId1)));
      expect(jsonEncode(ambiguous.data), isNot(contains(_rawContactId2)));
      expect(jsonEncode(ambiguous.data), isNot(contains('draft_id')));
      expect(jsonEncode(ambiguous.data), isNot(contains('confirmation_token')));

      await context.grant(run, AgentPermissionCategory.connectorMetadataRead);
      final selected = await kernel.execute(
        _call(run, 'agent_connector_resolve_recipients', {
          'query': 'scenario ada',
          'selected_contact_item_uuid': firstCandidate['contact_item_uuid'],
          'selected_email': 'scenario.ada.work@example.test',
        }),
      );

      expect(selected.hasError, isFalse);
      expect(selected.data['selection_required'], isFalse);
      expect(selected.data['resolved_count'], 1);
      expect(selected.data['resolved_email'], 'scenario.ada.work@example.test');
      expect(
        selected.data['selected_contact_item_uuid'],
        firstCandidate['contact_item_uuid'],
      );
      await context.expectAuditAndLogsExclude(run, [
        'scenario ada',
        'Scenario Ada',
        'scenario.ada@example.test',
        'scenario.ada.work@example.test',
        _rawContactId1,
        _rawContactId2,
      ], logs);
    });

    test(
      'invalid loaded Calendar artifacts report failure before approval',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final account = await context.seedCalendarAccount();
        final event = await context.seedCalendarEvent(account);
        final run = await context.createRun('Invalid calendar drafts');
        final kernel = AgentCapabilityKernel(
          [
            AgentDraftCalendarEventCreateCapability(
              context.runRepository,
              context.workspaceRepository,
              context.metadataRepository,
            ),
            AgentDraftCalendarEventUpdateCapability(
              context.runRepository,
              context.workspaceRepository,
              context.metadataRepository,
            ),
          ],
          runRepository: context.runRepository,
          permissionService: context.permissionService,
        );
        for (final fields in [
          {'attendees': List.generate(101, (i) => 'guest$i@example.com')},
          {
            'startTime': '2026-02-30T09:00:00Z',
            'endTime': '2026-02-30T10:00:00Z',
          },
          {
            'startTime': '2026-03-08T02:10:00',
            'endTime': '2026-03-08T02:40:00',
            'timeZone': 'America/New_York',
          },
        ]) {
          final artifact = await context.workspaceRepository.createArtifact(
            run: run,
            fileName: 'invalid_calendar.json',
            mimeType: agentCalendarEventDraftMimeType,
            content: jsonEncode({..._calendarDraft().toJson(), ...fields}),
            metadata: _calendarDraft().safeMetadata(),
          );
          for (final action in ['create', 'update']) {
            await context.grantCalendarArtifactWrite(run);
            logs.clear();
            final result = await kernel.execute(
              _call(run, 'agent_connector_draft_calendar_event_$action', {
                'account_id': account.id,
                'file_id': artifact.syncId ?? artifact.id.toString(),
                if (action == 'update') 'event_item_uuid': event.itemUuid,
              }),
            );
            expect(result.hasError, isTrue);
            expect(result.data['error_type'], 'invalid_payload');
            expect(result.data, isNot(contains('draft_id')));
            expect(
              logs.join('\n'),
              contains('agent.capability_execution.started'),
            );
            expect(
              logs.join('\n'),
              contains('agent.capability_execution.failed'),
            );
            await context.expectAuditAndLogsExclude(run, [
              _privateCalendarDescription,
              'guest100@example.com',
            ], logs);
          }
        }
        expect(context.writeClient.createCalls, 0);
        expect(context.writeClient.updateCalls, 0);
      },
    );

    test(
      'unconfirmed Calendar create update and delete stay blocked',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final account = await context.seedCalendarAccount();
        final event = await context.seedCalendarEvent(account);
        final run = await context.createRun('Calendar blocked writes');
        final artifact = await context.workspaceRepository.createArtifact(
          run: run,
          fileName: 'calendar_event_draft.json',
          content: _calendarDraft().toJsonString(),
          mimeType: agentCalendarEventDraftMimeType,
          metadata: _calendarDraft().safeMetadata(),
        );
        final kernel = AgentCapabilityKernel(
          [
            AgentDraftCalendarEventCreateCapability(
              context.runRepository,
              context.workspaceRepository,
              context.metadataRepository,
            ),
            AgentExecuteCalendarEventCreateCapability(
              context.runRepository,
              context.workspaceRepository,
              context.metadataRepository,
              context.writeClient,
            ),
            AgentDraftCalendarEventUpdateCapability(
              context.runRepository,
              context.workspaceRepository,
              context.metadataRepository,
            ),
            AgentExecuteCalendarEventUpdateCapability(
              context.runRepository,
              context.workspaceRepository,
              context.metadataRepository,
              context.writeClient,
            ),
            AgentDraftCalendarEventDeleteCapability(
              context.runRepository,
              context.metadataRepository,
            ),
            AgentExecuteCalendarEventDeleteCapability(
              context.runRepository,
              context.metadataRepository,
              context.writeClient,
            ),
          ],
          runRepository: context.runRepository,
          permissionService: context.permissionService,
        );
        final createArgs = {
          'account_id': account.id,
          'file_id': artifact.syncId ?? artifact.id.toString(),
        };
        final updateArgs = {...createArgs, 'event_item_uuid': event.itemUuid};
        final deleteArgs = {
          'account_id': account.id,
          'event_item_uuid': event.itemUuid,
        };

        await context.grantCalendarArtifactWrite(run);
        final createDraft = await kernel.execute(
          _call(run, 'agent_connector_draft_calendar_event_create', createArgs),
        );
        await context.grantCalendarArtifactWrite(run);
        final createBlocked = await kernel.execute(
          _call(run, 'agent_connector_execute_calendar_event_create', {
            ...createArgs,
            'draft_id': createDraft.data['draft_id'],
            'confirmation_token': createDraft.data['confirmation_token'],
          }),
        );

        await context.grantCalendarArtifactWrite(run);
        final updateDraft = await kernel.execute(
          _call(run, 'agent_connector_draft_calendar_event_update', updateArgs),
        );
        await context.grantCalendarArtifactWrite(run);
        final updateBlocked = await kernel.execute(
          _call(run, 'agent_connector_execute_calendar_event_update', {
            ...updateArgs,
            'draft_id': updateDraft.data['draft_id'],
            'confirmation_token': updateDraft.data['confirmation_token'],
          }),
        );

        await context.grantCalendarMetadataWrite(run);
        final deleteDraft = await kernel.execute(
          _call(run, 'agent_connector_draft_calendar_event_delete', deleteArgs),
        );
        await context.grantCalendarMetadataWrite(run);
        final deleteBlocked = await kernel.execute(
          _call(run, 'agent_connector_execute_calendar_event_delete', {
            ...deleteArgs,
            'draft_id': deleteDraft.data['draft_id'],
            'confirmation_token': deleteDraft.data['confirmation_token'],
          }),
        );

        expect(createDraft.hasError, isFalse);
        expect(updateDraft.hasError, isFalse);
        expect(deleteDraft.hasError, isFalse);
        expect(createDraft.data['status'], 'pending_confirmation');
        expect(updateDraft.data['status'], 'pending_confirmation');
        expect(deleteDraft.data['status'], 'pending_confirmation');
        expect(createBlocked.hasError, isTrue);
        expect(updateBlocked.hasError, isTrue);
        expect(deleteBlocked.hasError, isTrue);
        expect(
          createBlocked.data['error_type'],
          'external_action_invalidStatus',
        );
        expect(
          updateBlocked.data['error_type'],
          'external_action_invalidStatus',
        );
        expect(
          deleteBlocked.data['error_type'],
          'external_action_invalidStatus',
        );
        expect(context.writeClient.createCalls, 0);
        expect(context.writeClient.updateCalls, 0);
        expect(context.writeClient.deleteCalls, 0);
        await context.expectAuditAndLogsExclude(run, [
          _rawCalendarId,
          _rawCalendarEventId,
          _privateCalendarDescription,
          'scenario.attendee@example.test',
        ], logs);
      },
    );
  });
}

const _rawCalendarId = 'scenario-calendar-provider-secret';
const _rawAttendeeCalendarId = 'scenario-attendee-calendar-provider-secret';
const _rawCalendarEventId = 'scenario-event-provider-secret';
const _rawContactId1 = 'people/scenario-contact-secret-1';
const _rawContactId2 = 'people/scenario-contact-secret-2';
const _privateCalendarDescription =
    'PRIVATE SYNTHETIC CALENDAR DESCRIPTION SHOULD NOT PERSIST IN AUDIT';

AgentCapabilityCall _call(
  AgentRun run,
  String name,
  Map<String, dynamic> arguments,
) {
  return AgentCapabilityCall(
    run: run,
    name: name,
    arguments: arguments,
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: {name},
    ),
    modelId: 'scenario-model',
  );
}

GoogleCalendarSummary _calendarSummary({
  String providerCalendarId = _rawCalendarId,
  bool primary = true,
}) {
  return GoogleCalendarSummary(
    providerCalendarId: providerCalendarId,
    calendarIdAlias: googleCalendarIdAlias(providerCalendarId),
    primary: primary,
    timeZone: 'UTC',
  );
}

GoogleCalendarEventMetadata _calendarEventMetadata({
  String title = 'Scenario calendar event',
  String snippet = 'Synthetic event snippet.',
}) {
  return GoogleCalendarEventMetadata(
    providerEventId: _rawCalendarEventId,
    providerCalendarId: _rawCalendarId,
    calendarIdAlias: googleCalendarIdAlias(_rawCalendarId),
    startTime: DateTime.utc(2026, 6, 25, 9),
    endTime: DateTime.utc(2026, 6, 25, 9, 30),
    isAllDay: false,
    attendeeCount: 2,
    title: title,
    snippet: snippet,
    locationSummary: 'Scenario Room',
    timeZone: 'UTC',
    updatedAt: DateTime.utc(2026, 6, 24, 12),
  );
}

AgentCalendarEventDraft _calendarDraft() {
  return AgentCalendarEventDraft(
    title: 'Scenario calendar write review',
    startTime: '2026-06-25T11:00:00Z',
    endTime: '2026-06-25T11:30:00Z',
    timeZone: 'UTC',
    location: 'Scenario Room',
    attendees: const ['scenario.attendee@example.test'],
    description: _privateCalendarDescription,
    calendarTargetAlias: googleCalendarIdAlias(_rawCalendarId),
    sourceEventId: 'calendar-event-local-source',
    status: AgentCalendarEventDraftStatus.ready,
  );
}

GoogleContactMetadata _contact({
  required String providerContactId,
  required String displayName,
  required List<String> emails,
  int phoneCount = 0,
}) {
  return GoogleContactMetadata(
    providerContactId: providerContactId,
    displayName: displayName,
    emailAddresses: emails,
    phoneCount: phoneCount,
    updatedAt: DateTime.utc(2026, 6, 24, 9),
    sourceTypes: const ['CONTACT'],
  );
}

class _CalendarContactsScenarioContext {
  _CalendarContactsScenarioContext._({
    required this.tempRoot,
    required this.db,
    required this.metadataRepository,
    required this.metadataItemUpserter,
    required this.runRepository,
    required this.workspaceRepository,
    required this.permissionService,
    required this.calendarReadClient,
    required this.contactsSearchClient,
    required this.writeClient,
  });

  final Directory tempRoot;
  final AppDatabase db;
  final ConnectorMetadataRepository metadataRepository;
  final ConnectorMetadataItemUpserter metadataItemUpserter;
  final AgentRunRepository runRepository;
  final AgentWorkspaceRepository workspaceRepository;
  final AgentPermissionService permissionService;
  final _FakeCalendarReadClient calendarReadClient;
  final _FakeContactsSearchClient contactsSearchClient;
  final _RecordingCalendarWriteClient writeClient;

  static _CalendarContactsScenarioContext create() {
    final tempRoot = Directory.systemTemp.createTempSync(
      'calendar_contacts_workflow_scenario_',
    );
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
    final db = createTestDatabase();
    final metadataRepository = ConnectorMetadataRepository(db);
    final runRepository = AgentRunRepository(db);
    return _CalendarContactsScenarioContext._(
      tempRoot: tempRoot,
      db: db,
      metadataRepository: metadataRepository,
      metadataItemUpserter: ConnectorMetadataItemUpserter(
        metadataRepository: metadataRepository,
        now: () => DateTime.utc(2026, 6, 25, 12),
      ),
      runRepository: runRepository,
      workspaceRepository: AgentWorkspaceRepository(db),
      permissionService: AgentPermissionService(runRepository),
      calendarReadClient: _FakeCalendarReadClient(),
      contactsSearchClient: _FakeContactsSearchClient(),
      writeClient: _RecordingCalendarWriteClient(),
    );
  }

  Future<AgentRun> createRun(String title) {
    return runRepository.createRun(
      query: 'Synthetic Calendar Contacts scenario request',
      title: title,
      runType: 'agent_orchestrator',
    );
  }

  Future<ConnectorAccount> seedCalendarAccount() {
    return metadataRepository.upsertAccount(
      accountUuid: 'calendar-account-local',
      provider: ConnectorProviderType.googleCalendar.storageValue,
      providerAccountIdHash: 'calendar-account-hash',
      displayName: 'Scenario Calendar Account',
      grantedScopes: const [
        google_calendar.CalendarApi.calendarEventsReadonlyScope,
        google_calendar.CalendarApi.calendarEventsScope,
      ],
    );
  }

  Future<ConnectorAccount> seedContactsAccount() {
    return metadataRepository.upsertAccount(
      accountUuid: 'contacts-account-local',
      provider: ConnectorProviderType.googleContacts.storageValue,
      providerAccountIdHash: 'contacts-account-hash',
      displayName: 'Scenario Contacts Account',
      grantedScopes: const [
        google_people.PeopleServiceApi.contactsReadonlyScope,
      ],
    );
  }

  Future<ConnectorItem> seedCalendarEvent(ConnectorAccount account) {
    return metadataRepository.upsertItem(
      itemUuid: 'calendar-event-local',
      accountId: account.id,
      provider: ConnectorProviderType.googleCalendar.storageValue,
      itemType: ConnectorItemKind.event.storageValue,
      providerItemId: _rawCalendarEventId,
      providerItemIdHash: 'calendar-event-hash',
      parentProviderItemId: _rawCalendarId,
      parentProviderItemIdHash: 'calendar-parent-hash',
      title: 'Scenario calendar write review',
      mimeType: 'text/calendar',
      providerCreatedAt: DateTime.utc(2026, 6, 25, 11),
      providerUpdatedAt: DateTime.utc(2026, 6, 24, 12),
      snippet: 'Synthetic write review.',
      versionToken: 'calendar-version-1',
      metadata: {
        'calendarIdAlias': googleCalendarIdAlias(_rawCalendarId),
        'startTime': '2026-06-25T11:00:00.000Z',
        'endTime': '2026-06-25T11:30:00.000Z',
        'isAllDay': false,
        'attendeeCount': 1,
        'locationSummary': 'Scenario Room',
        'timeZone': 'UTC',
      },
    );
  }

  Future<void> grant(AgentRun run, AgentPermissionCategory category) {
    return permissionService.allowOnceForRun(runId: run.id, category: category);
  }

  Future<void> grantCalendarArtifactWrite(AgentRun run) async {
    await grant(run, AgentPermissionCategory.workspaceContentRead);
    await grant(run, AgentPermissionCategory.connectorMetadataRead);
    await grant(run, AgentPermissionCategory.connectorExternalWrite);
  }

  Future<void> grantCalendarMetadataWrite(AgentRun run) async {
    await grant(run, AgentPermissionCategory.connectorMetadataRead);
    await grant(run, AgentPermissionCategory.connectorExternalWrite);
  }

  Future<void> expectAuditAndLogsExclude(
    AgentRun run,
    List<String> sensitiveValues,
    List<String> logs,
  ) async {
    final steps = await runRepository.getSteps(run.id);
    final persisted = jsonEncode(
      steps
          .map(
            (step) => {
              'input': step.inputJson,
              'output': step.outputJson,
              'error': step.errorMessage,
            },
          )
          .toList(growable: false),
    );
    final logText = logs.join('\n');
    for (final value in sensitiveValues) {
      expect(persisted, isNot(contains(value)));
      expect(logText, isNot(contains(value)));
    }
  }

  Future<void> dispose() async {
    AppLogger.instance.clearSessionSink();
    AppDirectories.clearCache();
    await db.close();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  }
}

class _FakeCalendarReadClient implements GoogleCalendarReadClient {
  final readRequests = <GoogleCalendarReadRequest>[];
  final busyRequests = <GoogleCalendarBusyRequest>[];
  GoogleCalendarReadResult readResult = const GoogleCalendarReadResult(
    calendars: [],
    events: [],
    hasMore: false,
  );
  GoogleCalendarBusyResult busyResult = const GoogleCalendarBusyResult(
    calendars: [],
    intervals: [],
    hasMore: false,
  );

  @override
  Future<GoogleCalendarReadResult> listEvents(
    GoogleCalendarReadRequest request,
  ) async {
    readRequests.add(request);
    return readResult;
  }

  @override
  Future<GoogleCalendarBusyResult> listBusy(
    GoogleCalendarBusyRequest request,
  ) async {
    busyRequests.add(request);
    return busyResult;
  }
}

class _FakeContactsSearchClient implements GoogleContactsSearchClient {
  final requests = <GoogleContactsSearchRequest>[];
  GoogleContactsSearchResult result = const GoogleContactsSearchResult(
    contacts: [],
    hasMore: false,
  );

  @override
  Future<GoogleContactsSearchResult> search(
    GoogleContactsSearchRequest request,
  ) async {
    requests.add(request);
    return result;
  }
}

class _RecordingCalendarWriteClient implements CalendarWriteClient {
  int createCalls = 0;
  int updateCalls = 0;
  int deleteCalls = 0;

  @override
  Future<CalendarWriteValidationResult> validateCreate(
    CalendarEventCreateRequest request,
  ) async {
    return const CalendarWriteValidationResult.ok();
  }

  @override
  Future<CalendarWriteResult> createEvent(
    CalendarEventCreateRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    createCalls += 1;
    return CalendarWriteResult.ok({
      'status': 'executed',
      'action_type': 'calendar_create',
      'provider': ConnectorProviderType.googleCalendar.storageValue,
      'account_id': request.accountId,
      'event_item_uuid': 'calendar-created-local',
      'calendar_id_alias': request.calendarIdAlias,
      'attendee_count': request.draft.attendeeCount,
      'duration_minutes': request.draft.durationMinutes,
    });
  }

  @override
  Future<CalendarWriteValidationResult> validateUpdate(
    CalendarEventUpdateRequest request,
  ) async {
    return const CalendarWriteValidationResult.ok();
  }

  @override
  Future<CalendarWriteResult> updateEvent(
    CalendarEventUpdateRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    updateCalls += 1;
    return CalendarWriteResult.ok({
      'status': 'executed',
      'action_type': 'calendar_update',
      'provider': ConnectorProviderType.googleCalendar.storageValue,
      'account_id': request.accountId,
      'event_item_uuid': request.eventItemUuid,
      'attendee_count': request.draft.attendeeCount,
      'duration_minutes': request.draft.durationMinutes,
    });
  }

  @override
  Future<CalendarWriteValidationResult> validateDelete(
    CalendarEventDeleteRequest request,
  ) async {
    return const CalendarWriteValidationResult.ok();
  }

  @override
  Future<CalendarWriteResult> deleteEvent(
    CalendarEventDeleteRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    deleteCalls += 1;
    return CalendarWriteResult.ok({
      'status': 'executed',
      'action_type': 'calendar_delete',
      'provider': ConnectorProviderType.googleCalendar.storageValue,
      'account_id': request.accountId,
      'event_item_uuid': request.eventItemUuid,
      'attendee_count': 1,
    });
  }
}

class _FakePathProviderPlatform extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _FakePathProviderPlatform(this.root);

  final String root;

  String _ensure(String name) {
    final directory = Directory(p.join(root, name));
    if (!directory.existsSync()) {
      directory.createSync(recursive: true);
    }
    return directory.path;
  }

  @override
  Future<String?> getTemporaryPath() async => _ensure('tmp');

  @override
  Future<String?> getApplicationSupportPath() async => _ensure('support');

  @override
  Future<String?> getApplicationDocumentsPath() async => _ensure('docs');

  @override
  Future<String?> getApplicationCachePath() async => _ensure('cache');
}

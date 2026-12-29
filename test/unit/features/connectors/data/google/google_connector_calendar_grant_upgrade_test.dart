// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_calendar_event_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_connector_auth_recovery.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_account_service.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_read_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_write_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_repository.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_item_upserter.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../../helpers/fake_connector_secure_account_store.dart';
import '../../../../../helpers/test_database.dart';

const _discoveryScope =
    google_calendar.CalendarApi.calendarCalendarlistReadonlyScope;
const _readScope = google_calendar.CalendarApi.calendarEventsReadonlyScope;
const _writeScope = google_calendar.CalendarApi.calendarEventsScope;
const _calendar = 'synthetic-calendar';
const _event = {
  'id': 'synthetic-event',
  'start': {'dateTime': '2026-06-25T09:00:00Z'},
  'end': {'dateTime': '2026-06-25T09:30:00Z'},
};

final class _WorkspacePaths extends PathProviderPlatform {
  _WorkspacePaths(this.root);

  final Directory root;

  @override
  Future<String?> getApplicationSupportPath() async => root.path;

  @override
  Future<String?> getApplicationDocumentsPath() async => root.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'fresh read supports availability and separate consent enables only confirmed create',
    () async {
      final root = await Directory.systemTemp.createTemp('calendar_grant_');
      final previousPaths = PathProviderPlatform.instance;
      AppDirectories.clearCache();
      PathProviderPlatform.instance = _WorkspacePaths(root);
      addTearDown(() async {
        AppDirectories.clearCache();
        PathProviderPlatform.instance = previousPaths;
        await root.delete(recursive: true);
      });
      final db = createTestDatabase();
      addTearDown(db.close);
      final metadata = ConnectorMetadataRepository(db);
      final runs = AgentRunRepository(db);
      final workspace = AgentWorkspaceRepository(db);
      final adapter = _SyntheticCalendarGrant();
      final requests = <http.Request>[];
      final factory = GoogleConnectorClientFactory(
        signInAdapter: adapter,
        httpClientFactory: () => MockClient((request) async {
          requests.add(request);
          return _providerResponse(
            request,
            adapter.issued[request.headers['authorization']]!,
          );
        }),
      );
      addTearDown(factory.dispose);
      final accounts = GoogleConnectorAccountService(
        clientFactory: factory,
        metadataRepository: metadata,
        connectorRepository: ConnectorRepositoryImpl(
          db,
          metadata: metadata,
          secureAccountStore: FakeConnectorSecureAccountStore(),
        ),
      );
      final target = (await accounts.connect()).singleWhere(
        (row) => row.provider == ConnectorProviderType.googleCalendar,
      );
      final run = await runs.createRun(query: 'synthetic', title: 'synthetic');
      AgentCapabilityCall call(String name, Map<String, dynamic> arguments) =>
          AgentCapabilityCall(
            run: run,
            name: name,
            arguments: arguments,
            executionScope: AgentCapabilityExecutionScope(
              runtimeTier: AgentCapabilityTier.agent,
              advertisedCapabilityNames: {name},
            ),
          );

      final availability = AgentFindCalendarAvailabilityCapability(
        metadataRepository: metadata,
        calendarReadClient: GoogleCalendarReadClient(factory),
      );
      final read = await availability.execute(
        call(availability.definition.name, {
          'account_id': target.id,
          'start_time': '2026-06-25T08:00:00Z',
          'end_time': '2026-06-25T12:00:00Z',
          'duration_minutes': 30,
        }),
      );
      expect(read.hasError, isFalse);
      expect(read.data['candidate_slots'], isNotEmpty);
      expect(requests, hasLength(2));
      expect(requests.first.url.queryParameters['minAccessRole'], 'reader');
      expect(adapter.approved, containsAll([_discoveryScope, _readScope]));
      expect(adapter.approved, isNot(contains(_writeScope)));
      requests.clear();

      final draft = AgentCalendarEventDraft(
        title: 'Synthetic event',
        startTime: '2026-06-25T09:00:00Z',
        endTime: '2026-06-25T09:30:00Z',
        timeZone: 'UTC',
        calendarTargetAlias: googleCalendarIdAlias(_calendar),
        status: AgentCalendarEventDraftStatus.ready,
      );
      final artifact = await workspace.createArtifact(
        run: run,
        fileName: 'event.json',
        content: draft.toJsonString(),
        mimeType: agentCalendarEventDraftMimeType,
        metadata: draft.safeMetadata(),
      );
      final review = AgentDraftCalendarEventCreateCapability(
        runs,
        workspace,
        metadata,
      );
      final execute = AgentExecuteCalendarEventCreateCapability(
        runs,
        workspace,
        metadata,
        GoogleCalendarWriteClient(
          clientFactory: factory,
          metadataRepository: metadata,
        ),
      );
      final artifactTarget = {'account_id': target.id, 'file_id': artifact.id};
      final reviewed = await review.execute(
        call(review.definition.name, artifactTarget),
      );
      expect(reviewed.data['status'], 'pending_confirmation');
      final executeCall = call(execute.definition.name, {
        ...artifactTarget,
        'draft_id': reviewed.data['draft_id'],
        'confirmation_token': reviewed.data['confirmation_token'],
      });
      final unconfirmed = await execute.execute(executeCall);
      expect(unconfirmed.hasError, isTrue);
      expect(requests, isEmpty);
      await runs.confirmExternalActionDraft(
        runId: run.id,
        draftId: reviewed.data['draft_id'] as String,
        confirmationToken: reviewed.data['confirmation_token'] as String,
      );
      final blocked = await execute.execute(executeCall);
      expect(blocked.data['error_type'], 'scope_missing');
      expect(blocked.data[agentConnectorMissingScopeClassResultKey], 'write');
      final recorded = await _recordPrivateRecovery(
        runs,
        run,
        execute,
        blocked,
        expectedRef: target.accountUuid,
      );
      expect(recorded.scopeClass, AgentConnectorScopeClass.write);
      expect(requests, isEmpty);
      expect(adapter.prompts, 1);

      final plan = await accounts.consentPlan(
        targetAccount: target,
        writeProduct: GoogleConnectorProduct.calendar,
      );
      expect(plan.newlyRequested, [
        GoogleConnectorOperation.calendarEventsWrite,
      ]);
      await accounts.grantWriteAccess(
        product: GoogleConnectorProduct.calendar,
        plan: plan,
      );
      final written = await execute.execute(executeCall);
      expect(written.data['status'], 'executed');
      expect(written.data['account_id'], target.id);
      expect(written.data, isNot(contains(agentConnectorAccountRefResultKey)));
      expect(adapter.prompts, 2);
      expect(requests.map((request) => request.method), ['GET', 'POST']);
      expect(requests.first.url.queryParameters['minAccessRole'], 'writer');
      expect(requests.last.url.path, endsWith('/calendars/$_calendar/events'));
      expect(requests.last.url.queryParameters['sendUpdates'], 'none');
    },
  );

  for (final legacyGrant in [true, false]) {
    test(
      legacyGrant
          ? 'legacy availability names the affected account and offers no free slots'
          : 'provider denial during calendar discovery offers no free slots or scope recovery',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final metadata = ConnectorMetadataRepository(db);
        final runs = AgentRunRepository(db);
        final adapter = _SyntheticCalendarGrant();
        final requests = <http.Request>[];
        if (!legacyGrant) {
          adapter.approved.addAll([_readScope, _discoveryScope]);
        }
        final factory = GoogleConnectorClientFactory(
          signInAdapter: adapter,
          httpClientFactory: () => MockClient((request) async {
            requests.add(request);
            return _providerResponse(request, const {_readScope});
          }),
        );
        addTearDown(factory.dispose);
        final legacy = await metadata.upsertAccount(
          provider: ConnectorProviderType.googleCalendar.storageValue,
          providerAccountIdHash: adapter.currentIdentity.providerAccountIdHash,
          grantedScopes: [_readScope, if (!legacyGrant) _discoveryScope],
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final capability = AgentFindCalendarAvailabilityCapability(
          metadataRepository: metadata,
          calendarReadClient: GoogleCalendarReadClient(factory),
        );
        final kernel = AgentCapabilityKernel(
          [capability],
          runRepository: runs,
          permissionService: AgentPermissionService(runs),
        );
        final run = await runs.createRun(
          query: 'synthetic',
          title: 'synthetic',
        );
        final result = await kernel.execute(
          AgentCapabilityCall(
            run: run,
            name: capability.definition.name,
            arguments: {
              'account_id': legacy.id,
              'start_time': '2026-06-25T08:00:00Z',
              'end_time': '2026-06-25T12:00:00Z',
              'duration_minutes': 30,
            },
            executionScope: AgentCapabilityExecutionScope(
              runtimeTier: AgentCapabilityTier.agent,
              advertisedCapabilityNames: {capability.definition.name},
            ),
          ),
        );
        if (legacyGrant) {
          expect(result.data['error_type'], 'scope_missing');
          expect(result.data[agentConnectorMissingScopeClassResultKey], 'read');
          final recorded = await _recordPrivateRecovery(
            runs,
            run,
            capability,
            result,
            expectedRef: legacy.accountUuid,
          );
          expect(recorded.scopeClass, AgentConnectorScopeClass.read);
          expect(adapter.issued, isEmpty);
          expect(requests, isEmpty);
        } else {
          expect(result.data['error_type'], 'provider_permission_denied');
          expect(result.data[agentConnectorMissingScopeClassResultKey], isNull);
          expect(requests.single.url.path, endsWith('/calendarList'));
        }
        expect(result.data['candidate_slots'], isNull);
        expect(adapter.prompts, 0);
        expect(logs.join(), contains('agent.capability_execution.failed'));
        expect(logs.join(), isNot(contains(_readScope)));
        expect(
          logs.join(),
          isNot(contains(adapter.currentIdentity.providerAccountIdHash)),
        );
      },
    );
  }

  test(
    'Calendar recovery UUID stays private and cannot match a different account with the same row ID',
    () async {
      final db = createTestDatabase();
      final otherDevice = createTestDatabase();
      addTearDown(db.close);
      addTearDown(otherDevice.close);
      final metadata = ConnectorMetadataRepository(db);
      final runs = AgentRunRepository(db);
      final adapter = _SyntheticCalendarGrant();
      final factory = GoogleConnectorClientFactory(
        signInAdapter: adapter,
        httpClientFactory: () =>
            throw StateError('Recovery must refuse before HTTP'),
      );
      addTearDown(factory.dispose);
      final legacy = await metadata.upsertAccount(
        provider: ConnectorProviderType.googleCalendar.storageValue,
        providerAccountIdHash: adapter.currentIdentity.providerAccountIdHash,
        grantedScopes: const [_readScope],
      );
      const otherHash = 'other-google-account';
      final ready = await metadata.upsertAccount(
        provider: ConnectorProviderType.googleCalendar.storageValue,
        providerAccountIdHash: otherHash,
        grantedScopes: const [_readScope, _discoveryScope, _writeScope],
      );
      final reused = await ConnectorMetadataRepository(otherDevice)
          .upsertAccount(
            accountUuid: ready.accountUuid,
            provider: ready.provider,
            providerAccountIdHash: ready.providerAccountIdHash,
            grantedScopes: const [_readScope, _discoveryScope, _writeScope],
          );
      expect(reused.id, legacy.id);
      expect(reused.accountUuid, isNot(legacy.accountUuid));
      expect(
        googleConnectorProductAccess(
          grantedScopes: const [_readScope, _discoveryScope, _writeScope],
          product: GoogleConnectorProduct.calendar,
        ).readGranted,
        isTrue,
      );

      final list = AgentListCalendarEventsCapability(
        metadataRepository: metadata,
        metadataItemUpserter: ConnectorMetadataItemUpserter(
          metadataRepository: metadata,
        ),
        calendarReadClient: GoogleCalendarReadClient(factory),
      );
      final run = await runs.createRun(query: 'synthetic', title: 'synthetic');
      AgentCapabilityCall call(int accountId) => AgentCapabilityCall(
        run: run,
        name: list.definition.name,
        arguments: {
          'account_id': accountId,
          'start_time': '2026-06-25T08:00:00Z',
          'end_time': '2026-06-25T12:00:00Z',
        },
        executionScope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: {list.definition.name},
        ),
      );

      final blocked = await list.execute(call(legacy.id));
      expect(blocked.data['error_type'], 'scope_missing');
      final selected = await _recordPrivateRecovery(
        runs,
        run,
        list,
        blocked,
        expectedRef: legacy.accountUuid,
      );
      expect(selected.scopeClass, AgentConnectorScopeClass.read);
      expect(selected.accountRef, isNot(reused.accountUuid));

      final absent = await list.execute(call(ready.id + 1));
      expect(absent.data['error_type'], 'not_connected');
      final unresolved = await _recordPrivateRecovery(
        runs,
        run,
        list,
        absent,
        expectedRef: null,
      );
      expect(unresolved.hasAccountRef, isTrue);
      expect(unresolved.accountRef, isNull);
      expect(adapter.issued, isEmpty);
    },
  );
}

Future<AgentConnectorAuthRecovery> _recordPrivateRecovery(
  AgentRunRepository runs,
  AgentRun run,
  AgentCapabilityExecutor capability,
  AgentCapabilityResult result, {
  required String? expectedRef,
}) async {
  final definition = capability.definition;
  expect(result.data, contains(agentConnectorAccountRefResultKey));
  expect(result.data[agentConnectorAccountRefResultKey], expectedRef);
  expect(result.data, isNot(contains('account_id')));

  final recovery = AgentConnectorAuthRecovery.fromCapabilityResult(
    capabilityName: definition.name,
    data: result.data,
  )!;
  await runs.updateActiveRunMetadata(
    id: run.id,
    update: (metadata) => {
      ...metadata,
      agentConnectorAuthRecoveryMetadataKey: recovery.toJson(),
    },
  );
  final persisted = await runs.getRun(run.id);
  final recorded = AgentConnectorAuthRecovery.fromRunMetadata(
    runs.decodeMetadata(persisted.metadata),
  )!;
  expect(recorded.hasAccountRef, isTrue);
  expect(recorded.accountRef, expectedRef);

  final outcome = ToolExecutionOutcome.fromKernel(
    KernelInvocationResult(
      kernelName: definition.name,
      result: result,
      purity: definition.purity,
      dispatched: true,
    ),
  );
  final modelData = jsonDecode(outcome.content) as Map<String, dynamic>;
  expect(modelData, isNot(contains(agentConnectorAccountRefResultKey)));
  expect(modelData, isNot(contains('account_id')));
  expect(modelData['error_type'], result.data['error_type']);
  if (expectedRef != null) {
    expect(outcome.content, isNot(contains(expectedRef)));
  }
  return recorded;
}

http.Response _providerResponse(http.Request request, Set<String> scopes) {
  final discovery = request.url.path.endsWith('/calendarList');
  final write = request.method == 'POST';
  final required = discovery
      ? _discoveryScope
      : write
      ? _writeScope
      : _readScope;
  final allowed = scopes.contains(required);
  final Map<String, Object> body;
  if (!allowed) {
    body = {
      'error': {
        'code': 403,
        'message': 'Insufficient scope',
        'errors': [
          {'reason': 'insufficientPermissions'},
        ],
      },
    };
  } else if (discovery) {
    body = {
      'items': [
        {'id': _calendar, 'primary': true, 'timeZone': 'UTC'},
      ],
    };
  } else {
    body = write
        ? _event
        : {
            'items': [_event],
          };
  }
  return http.Response(
    jsonEncode(body),
    allowed ? 200 : 403,
    headers: const {'content-type': 'application/json'},
  );
}

class _SyntheticCalendarGrant implements GoogleConnectorSignInAdapter {
  final approved = <String>{};
  final issued = <String, Set<String>>{};
  var prompts = 0;

  @override
  GoogleConnectorSignInIdentity get currentIdentity =>
      const GoogleConnectorSignInIdentity(
        id: 'calendar-account',
        email: 'calendar@example.test',
      );

  @override
  Future<void> initialize({String? clientId, String? serverClientId}) async {}

  @override
  bool supportsAuthenticate() => true;

  @override
  Future<GoogleConnectorSignInIdentity> authenticate({
    required List<String> scopeHint,
  }) async => currentIdentity;

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
    String? expectedProviderAccountIdHash,
  }) async {
    if (promptIfNecessary) {
      prompts++;
      approved.addAll(scopes);
    }
    if (!approved.containsAll(scopes)) return null;
    final bearer = 'Bearer synthetic-${issued.length}';
    issued[bearer] = scopes.toSet();
    return {'Authorization': bearer};
  }

  @override
  Future<void> disconnect() async {}
}

// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:http/http.dart' as http;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/domain/agent_calendar_event_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_auth_models.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_read_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_write_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';

import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../../helpers/test_database.dart';

const _calendarIdentity = GoogleConnectorSignInIdentity(
  id: 'calendar-account-1',
  email: 'calendar@example.com',
);

void main() {
  group('GoogleCalendarWriteClient', () {
    late AppDatabase db;
    late ConnectorMetadataRepository metadataRepository;
    late _FakeGoogleSignInAdapter signInAdapter;
    late _QueueHttpClient httpClient;
    late GoogleCalendarWriteClient client;

    setUp(() {
      db = createTestDatabase();
      metadataRepository = ConnectorMetadataRepository(db);
      signInAdapter = _FakeGoogleSignInAdapter();
      httpClient = _QueueHttpClient();
      client = GoogleCalendarWriteClient(
        clientFactory: GoogleConnectorClientFactory(
          signInAdapter: signInAdapter,
          httpClientFactory: () => httpClient,
        ),
        metadataRepository: metadataRepository,
      );
    });

    tearDown(() async {
      await db.close();
    });

    test(
      'pre-dispatch scope refusal can repair and retry the same approval',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final account = await _seedCalendarAccount(metadataRepository);
        final item = await _seedCalendarEvent(metadataRepository, account);
        await metadataRepository.upsertAccount(
          accountUuid: account.accountUuid,
          provider: account.provider,
          providerAccountIdHash: account.providerAccountIdHash,
          grantedScopes: const [
            google_calendar.CalendarApi.calendarEventsReadonlyScope,
          ],
        );
        final runs = AgentRunRepository(db);
        final run = await runs.createRun(
          query: 'synthetic',
          title: 'synthetic',
        );
        final draftResult =
            await AgentDraftCalendarEventDeleteCapability(
              runs,
              metadataRepository,
            ).execute(
              AgentCapabilityCall(
                executionScope: AgentCapabilityExecutionScope(
                  runtimeTier: AgentCapabilityTier.agent,
                  advertisedCapabilityNames: const {},
                ),
                run: run,
                name: 'agent_connector_draft_calendar_event_delete',
                arguments: {
                  'account_id': account.id,
                  'event_item_uuid': item.itemUuid,
                },
              ),
            );
        final draftId = draftResult.data['draft_id'] as String;
        final token = draftResult.data['confirmation_token'] as String;
        await runs.confirmExternalActionDraft(
          runId: run.id,
          draftId: draftId,
          confirmationToken: token,
        );
        final capability = AgentExecuteCalendarEventDeleteCapability(
          runs,
          metadataRepository,
          client,
        );
        final call = AgentCapabilityCall(
          executionScope: AgentCapabilityExecutionScope(
            runtimeTier: AgentCapabilityTier.agent,
            advertisedCapabilityNames: const {},
          ),
          run: run,
          name: 'agent_connector_execute_calendar_event_delete',
          arguments: {
            'account_id': account.id,
            'event_item_uuid': item.itemUuid,
            'draft_id': draftId,
            'confirmation_token': token,
          },
        );
        final refused = await capability.execute(call);
        expect(refused.data['error_type'], 'scope_missing');
        expect(httpClient.requests, isEmpty);
        final state = AgentExternalActionDraftState.fromRunMetadata(
          runs.decodeMetadata((await runs.getRun(run.id)).metadata),
        );
        expect(
          state.draftById(draftId)!.status,
          AgentExternalActionDraftStatus.confirmed,
        );
        expect(logs.join(), contains('agent.calendar_pre_dispatch.blocked'));
        expect(logs.join(), contains('reason=scope_missing'));
        expect(logs.join(), contains('errorCode=operation_invalid_state'));
        await _seedCalendarAccount(metadataRepository);
        signInAdapter.headerQueue.add(_authHeaders());
        httpClient.responses.add(_jsonResponse(const {}));
        final retry = await capability.execute(call);
        expect(retry.hasError, isFalse);
        expect(httpClient.requests.single.method, 'DELETE');
        final replay = await capability.execute(call);
        expect(replay.hasError, isTrue);
        expect(httpClient.requests, hasLength(1));
      },
    );

    test(
      'authorization refusal carries proof before mutation dispatch',
      () async {
        final account = await _seedCalendarAccount(metadataRepository);
        final item = await _seedCalendarEvent(metadataRepository, account);
        signInAdapter.headerQueue.add(null);
        final result = await client.deleteEvent(
          CalendarEventDeleteRequest(
            accountId: account.id,
            eventItemUuid: item.itemUuid,
            reviewedEtag: '"calendar-version-1"',
          ),
        );
        expect(result.errorType, CalendarWriteErrorType.notConnected);
        expect(result.preDispatchRefusal, isNotNull);
        expect(httpClient.requests, isEmpty);
      },
    );

    test(
      'recovery is atomic and rejects stale attempts and reused receipts',
      () async {
        final runs = AgentRunRepository(db);
        final run = await runs.createRun(
          query: 'synthetic',
          title: 'synthetic',
        );
        final now = DateTime.now().toUtc();
        final binding = agentExternalActionOperationBindingHash(
          provider: 'calendar',
          actionType: AgentExternalActionType.calendarDelete,
          payload: const {'account_id': 1},
        );
        final draft = await runs.createExternalActionDraft(
          runId: run.id,
          provider: 'calendar',
          actionType: AgentExternalActionType.calendarDelete,
          targetSummary: 'Synthetic event',
          riskLevel: AgentExternalActionRiskLevel.high,
          sanitizedPayloadSummary: 'Delete synthetic event',
          expiresAt: now.add(const Duration(hours: 1)),
          operationBindingHash: binding,
        );
        await runs.confirmExternalActionDraft(
          runId: run.id,
          draftId: draft.id,
          confirmationToken: draft.confirmationToken,
        );
        Future<AgentExternalActionDraftMutationResult> start() =>
            runs.markExternalActionDraftExecuting(
              runId: run.id,
              draftId: draft.id,
              confirmationToken: draft.confirmationToken,
              provider: 'calendar',
              actionType: AgentExternalActionType.calendarDelete,
              requiredOperationBindingHash: binding,
              now: now,
            );
        final claimed = await start();
        final refused = await client.deleteEvent(
          const CalendarEventDeleteRequest(
            accountId: -1,
            eventItemUuid: 'synthetic',
          ),
        );
        final receipt = refused.preDispatchRefusal!;
        Future<AgentExternalActionDraftMutationResult> restore(
          DateTime attempt, {
          String? hash,
          String? token,
        }) => runs.restoreCalendarActionAfterPreDispatchRefusal(
          runId: run.id,
          draftId: draft.id,
          confirmationToken: token ?? draft.confirmationToken,
          actionType: AgentExternalActionType.calendarDelete,
          operationBindingHash: hash ?? binding,
          executionStartedAt: attempt,
          receipt: receipt,
        );
        final attempt = claimed.draft!.executionStartedAt!;
        expect((await restore(attempt, hash: '0' * 64)).applied, isFalse);
        expect((await restore(attempt, token: 'wrong-token')).applied, isFalse);
        expect(
          (await restore(
            attempt.subtract(const Duration(microseconds: 1)),
          )).applied,
          isFalse,
        );
        final concurrent = await Future.wait([
          restore(attempt),
          restore(attempt),
        ]);
        expect(concurrent.where((result) => result.applied), hasLength(1));
        final retry = await start();
        expect(retry.applied, isTrue);
        expect(retry.draft!.executionStartedAt!.isAfter(attempt), isTrue);
        expect((await restore(attempt)).applied, isFalse);
        expect(
          (await restore(retry.draft!.executionStartedAt!)).applied,
          isFalse,
        );
        final lookup = await runs.lookupConfirmedExternalActionDraft(
          runId: run.id,
          draftId: draft.id,
          confirmationToken: draft.confirmationToken,
          provider: 'calendar',
          actionType: AgentExternalActionType.calendarDelete,
          requiredOperationBindingHash: binding,
        );
        expect(
          lookup.status,
          AgentExternalActionDraftGuardStatus.alreadyExecuting,
        );
      },
    );

    for (final status in [412, 503]) {
      test(
        'dispatched refusal $status cannot replay a confirmed Calendar delete',
        () async {
          final account = await _seedCalendarAccount(metadataRepository);
          final item = await _seedCalendarEvent(metadataRepository, account);
          final runs = AgentRunRepository(db);
          final run = await runs.createRun(
            query: 'synthetic',
            title: 'synthetic',
          );
          final arguments = <String, dynamic>{
            'account_id': account.id,
            'event_item_uuid': item.itemUuid,
          };
          AgentCapabilityCall call(String name) => AgentCapabilityCall(
            run: run,
            name: name,
            arguments: arguments,
            executionScope: AgentCapabilityExecutionScope(
              runtimeTier: AgentCapabilityTier.agent,
              advertisedCapabilityNames: {name},
            ),
          );
          final draft = await AgentDraftCalendarEventDeleteCapability(
            runs,
            metadataRepository,
          ).execute(call('agent_connector_draft_calendar_event_delete'));
          arguments.addAll({
            'draft_id': draft.data['draft_id'],
            'confirmation_token': draft.data['confirmation_token'],
          });
          await runs.confirmExternalActionDraft(
            runId: run.id,
            draftId: arguments['draft_id'] as String,
            confirmationToken: arguments['confirmation_token'] as String,
          );
          signInAdapter.headerQueue.add(_authHeaders());
          httpClient.responses.add(
            _jsonResponse({
              'error': {'code': status, 'message': 'Synthetic refusal'},
            }, statusCode: status),
          );
          final capability = AgentExecuteCalendarEventDeleteCapability(
            runs,
            metadataRepository,
            client,
          );
          final first = await capability.execute(
            call('agent_connector_execute_calendar_event_delete'),
          );
          expect(first.hasError, isTrue);
          final replay = await capability.execute(
            call('agent_connector_execute_calendar_event_delete'),
          );
          expect(replay.data['error_type'], 'external_action_alreadyExecuting');
          expect(httpClient.requests, hasLength(1));
          final persisted = await runs.listExternalActionDrafts(runId: run.id);
          expect(
            persisted.single.status,
            AgentExternalActionDraftStatus.executing,
          );
        },
      );
    }

    for (final deleting in [false, true]) {
      test(
        'remote precondition conflict consumes dispatched ${deleting ? "delete" : "update"}',
        () async {
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final account = await _seedCalendarAccount(metadataRepository);
          final item = await _seedCalendarEvent(metadataRepository, account);
          signInAdapter.headerQueue.add(_authHeaders());
          if (!deleting) {
            httpClient.responses.add(
              _eventResponse(etag: '"newer-remote-version"'),
            );
          }
          httpClient.responses.add(
            _jsonResponse({
              'error': {'code': 412, 'message': 'Precondition Failed'},
            }, statusCode: 412),
          );
          final result = deleting
              ? await client.deleteEvent(
                  CalendarEventDeleteRequest(
                    accountId: account.id,
                    eventItemUuid: item.itemUuid,
                    reviewedEtag: '"calendar-version-1"',
                  ),
                )
              : await client.updateEvent(
                  CalendarEventUpdateRequest(
                    accountId: account.id,
                    eventItemUuid: item.itemUuid,
                    reviewedEtag: '"calendar-version-1"',
                    draft: _draft(),
                  ),
                );
          expect(result.errorType, CalendarWriteErrorType.conflict);
          expect(logs.join(), contains('agent.calendar_mutation.blocked'));
          expect(logs.join(), contains('reason=conflict'));
          expect(logs.join(), contains('errorCode=operation_invalid_state'));
          expect(result.preDispatchRefusal, isNull);
          expect(
            httpClient.requests.last.headers['if-match'],
            '"calendar-version-1"',
          );
          expect(
            httpClient.requests.last.url.queryParameters['sendUpdates'],
            'none',
          );
        },
      );
    }

    test(
      'creates events with Calendar write scope and provider notifications off',
      () async {
        final account = await _seedCalendarAccount(
          metadataRepository,
          grantedScopes: _createScopes,
        );
        signInAdapter.headerQueue.add(_authHeaders());
        httpClient.responses
          ..add(
            _jsonResponse({
              'items': [
                {
                  'id': 'calendar-primary',
                  'primary': true,
                  'timeZone': 'Europe/Warsaw',
                },
              ],
            }),
          )
          ..add(_eventResponse());

        final result = await client.createEvent(
          CalendarEventCreateRequest(accountId: account.id, draft: _draft()),
        );

        expect(result.ok, isTrue, reason: result.data.toString());
        expect(result.data['status'], 'executed');
        expect(
          result.data['provider'],
          ConnectorProviderType.googleCalendar.storageValue,
        );
        expect(result.data['attendee_count'], 1);
        final encodedResult = jsonEncode(result.data);
        expect(encodedResult, isNot(contains('Private planning review')));
        expect(encodedResult, isNot(contains('Private agenda')));
        expect(encodedResult, isNot(contains('Room 42')));
        expect(encodedResult, isNot(contains('attendee@example.com')));
        expect(encodedResult, isNot(contains('provider-event-1')));
        expect(encodedResult, isNot(contains('calendar-primary')));

        expect(signInAdapter.authorizationRequests.single.scopes, [
          google_calendar.CalendarApi.calendarEventsScope,
          google_calendar.CalendarApi.calendarCalendarlistReadonlyScope,
        ]);
        expect(
          signInAdapter.authorizationRequests.single.scopes,
          isNot(
            contains(google_calendar.CalendarApi.calendarEventsReadonlyScope),
          ),
        );

        expect(httpClient.requests, hasLength(2));
        final calendarList = httpClient.requests[0];
        expect(calendarList.method, 'GET');
        expect(calendarList.url.path, endsWith('/calendarList'));
        expect(calendarList.url.queryParameters['minAccessRole'], 'writer');

        final insert = httpClient.requests[1];
        expect(insert.method, 'POST');
        expect(insert.url.path, contains('/calendars/calendar-primary/events'));
        expect(insert.url.queryParameters['sendUpdates'], 'none');
        final body =
            jsonDecode(utf8.decode(insert.bodyBytes)) as Map<String, dynamic>;
        expect(body['summary'], 'Private planning review');
        expect(body['description'], 'Private agenda');
        expect(body['location'], 'Room 42');
        expect(body['attendees'], hasLength(1));
      },
    );

    group('create with an idempotency key', () {
      const key = 'operation-binding-1';
      final derivedId = sha256
          .convert(utf8.encode('unbound_calendar_event_id_v1:$key'))
          .toString();

      Future<CalendarWriteResult> createAfterConflict(
        http.StreamedResponse existing,
      ) async {
        final account = await _seedCalendarAccount(
          metadataRepository,
          grantedScopes: _createScopes,
        );
        signInAdapter.headerQueue.add(_authHeaders());
        httpClient.responses
          ..add(
            _jsonResponse({
              'items': [
                {
                  'id': 'calendar-primary',
                  'primary': true,
                  'timeZone': 'Europe/Warsaw',
                },
              ],
            }),
          )
          ..add(
            _jsonResponse({
              'error': {
                'code': 409,
                'message': 'The requested identifier already exists.',
                'errors': [
                  {'reason': 'duplicate'},
                ],
              },
            }, statusCode: 409),
          )
          ..add(existing);
        return client.createEvent(
          CalendarEventCreateRequest(
            accountId: account.id,
            draft: _draft(),
            idempotencyKey: key,
          ),
        );
      }

      test('reuses the event an earlier attempt already created', () async {
        final result = await createAfterConflict(_eventResponse(id: derivedId));

        expect(result.ok, isTrue, reason: result.data.toString());
        expect(result.data['status'], 'executed');
        expect(httpClient.requests, hasLength(3));
        final insert = httpClient.requests[1];
        expect(insert.method, 'POST');
        final body =
            jsonDecode(utf8.decode(insert.bodyBytes)) as Map<String, dynamic>;
        expect(body['id'], derivedId);
        expect(derivedId, matches(RegExp(r'^[0-9a-f]{64}$')));
        final lookup = httpClient.requests[2];
        expect(lookup.method, 'GET');
        expect(
          lookup.url.path,
          endsWith('/calendars/calendar-primary/events/$derivedId'),
        );
        final item = await metadataRepository.getItem(
          accountId: result.data['account_id'] as int,
          itemUuid: result.data['event_item_uuid'] as String,
        );
        expect(item?.providerItemId, derivedId);
      });

      test('reports a conflict when the earlier event was deleted', () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        final result = await createAfterConflict(
          _eventResponse(id: derivedId, status: 'cancelled'),
        );

        expect(result.ok, isFalse);
        expect(result.errorType, CalendarWriteErrorType.conflict);
        expect(result.preDispatchRefusal, isNull);
        expect(httpClient.requests, hasLength(3));
        expect(logs.join(), contains('agent.calendar_mutation.blocked'));
        expect(logs.join(), contains('reason=conflict'));
        expect(logs.join(), contains('errorCode=operation_invalid_state'));
        expect(logs.join(), isNot(contains('errorRuntimeType=')));
      });

      test(
        'reports a conflict when the earlier event cannot be read',
        () async {
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);

          final result = await createAfterConflict(
            _jsonResponse({
              'error': {'code': 404, 'message': 'Not Found'},
            }, statusCode: 404),
          );

          expect(result.ok, isFalse);
          expect(result.errorType, CalendarWriteErrorType.conflict);
          expect(result.preDispatchRefusal, isNull);
          expect(httpClient.requests, hasLength(3));
          expect(logs.join(), contains('agent.calendar_mutation.blocked'));
          expect(logs.join(), contains('reason=conflict'));
          expect(logs.join(), contains('errorCode=operation_invalid_state'));
          // The logger collapses provider error types off its allowlist.
          expect(logs.join(), contains('errorRuntimeType=ApplicationError'));
        },
      );
    });

    group('transport failure around a create', () {
      const calendarList = {
        'items': [
          {'id': 'calendar-primary', 'primary': true},
        ],
      };

      Future<CalendarWriteResult> create() async {
        final account = await _seedCalendarAccount(
          metadataRepository,
          grantedScopes: _createScopes,
        );
        signInAdapter.headerQueue.add(_authHeaders());
        return client.createEvent(
          CalendarEventCreateRequest(accountId: account.id, draft: _draft()),
        );
      }

      for (final (name, error) in <(String, Object)>[
        ('timeout', TimeoutException('synthetic')),
        ('client exception', http.ClientException('synthetic')),
        ('socket exception', const SocketException('synthetic')),
      ]) {
        test(
          '$name after the insert left the device is outcome unknown',
          () async {
            httpClient.responses.add(_jsonResponse(calendarList));
            httpClient.failure = (request) =>
                request.method == 'POST' ? error : null;

            final result = await create();

            expect(httpClient.requests.last.method, 'POST');
            expect(result.ok, isFalse);
            expect(result.preDispatchRefusal, isNull);
            expect(result.data['status'], 'failed');
            expect(result.data['outcome_unknown'], isTrue);
          },
        );
      }

      test(
        'timeout in the calendar-list read before dispatch is not',
        () async {
          httpClient.failure = (request) => TimeoutException('synthetic');

          final result = await create();

          expect(httpClient.requests.single.method, 'GET');
          expect(result.errorType, CalendarWriteErrorType.transientNetwork);
          expect(result.preDispatchRefusal, isNotNull);
          expect(result.data.containsKey('outcome_unknown'), isFalse);
        },
      );

      test('a definite provider answer to the insert is not', () async {
        httpClient.responses
          ..add(_jsonResponse(calendarList))
          ..add(
            _jsonResponse({
              'error': {'code': 429, 'message': 'synthetic'},
            }, statusCode: 429),
          );

        final result = await create();

        expect(httpClient.requests.last.method, 'POST');
        expect(result.errorType, CalendarWriteErrorType.transientNetwork);
        expect(result.preDispatchRefusal, isNull);
        expect(result.data.containsKey('outcome_unknown'), isFalse);
      });
    });

    test(
      'updates and deletes events with provider notifications off',
      () async {
        final account = await _seedCalendarAccount(metadataRepository);
        final item = await _seedCalendarEvent(metadataRepository, account);
        signInAdapter.headerQueue
          ..add(_authHeaders())
          ..add(_authHeaders());
        httpClient.responses
          ..add(_eventResponse())
          ..add(_eventResponse(summary: 'Updated private planning review'))
          ..add(_jsonResponse(const {}));

        final updated = await client.updateEvent(
          CalendarEventUpdateRequest(
            accountId: account.id,
            eventItemUuid: item.itemUuid,
            reviewedEtag: '"calendar-version-1"',
            draft: _draft(title: 'Updated private planning review'),
          ),
        );
        final deleted = await client.deleteEvent(
          CalendarEventDeleteRequest(
            accountId: account.id,
            eventItemUuid: item.itemUuid,
            reviewedEtag: '"calendar-version-1"',
          ),
        );

        expect(updated.ok, isTrue, reason: updated.data.toString());
        expect(deleted.ok, isTrue, reason: deleted.data.toString());
        expect(jsonEncode(updated.data), isNot(contains('provider-event-1')));
        expect(jsonEncode(deleted.data), isNot(contains('provider-event-1')));

        expect(httpClient.requests, hasLength(3));
        expect(httpClient.requests[0].method, 'GET');
        final update = httpClient.requests[1];
        expect(update.method, 'PUT');
        expect(update.headers['if-match'], '"calendar-version-1"');
        expect(update.url.path, contains('/calendars/calendar-primary/events'));
        expect(update.url.path, contains('/provider-event-1'));
        expect(update.url.queryParameters['sendUpdates'], 'none');

        final delete = httpClient.requests[2];
        expect(delete.method, 'DELETE');
        expect(delete.headers['if-match'], '"calendar-version-1"');
        expect(delete.url.path, contains('/calendars/calendar-primary/events'));
        expect(delete.url.path, contains('/provider-event-1'));
        expect(delete.url.queryParameters['sendUpdates'], 'none');
      },
    );

    test(
      'preserves unreviewed properties and attendee response metadata',
      () async {
        final account = await _seedCalendarAccount(metadataRepository);
        final item = await _seedCalendarEvent(metadataRepository, account);
        signInAdapter.headerQueue.add(_authHeaders());
        httpClient.responses
          ..add(
            _jsonResponse({
              'id': 'provider-event-1',
              'etag': '"calendar-version-1"',
              'start': {'dateTime': '2026-06-25T09:00:00+02:00'},
              'end': {'dateTime': '2026-06-25T09:30:00+02:00'},
              'visibility': 'private',
              'transparency': 'transparent',
              'reminders': {
                'useDefault': false,
                'overrides': [
                  {'method': 'popup', 'minutes': 17},
                ],
              },
              'extendedProperties': {
                'private': {'private-key': 'private-value'},
              },
              'location': 'Old room',
              'description': 'Old description',
              'attendees': [
                {
                  'email': 'attendee@example.com',
                  'responseStatus': 'accepted',
                  'optional': true,
                  'comment': 'Keep response',
                },
                {'email': 'removed@example.com', 'responseStatus': 'declined'},
              ],
            }),
          )
          ..add(_eventResponse());
        final result = await client.updateEvent(
          CalendarEventUpdateRequest(
            accountId: account.id,
            eventItemUuid: item.itemUuid,
            reviewedEtag: '"calendar-version-1"',
            draft: _draft().copyWith(location: '', description: ''),
          ),
        );
        expect(result.ok, isTrue);
        final update = httpClient.requests.last;
        final body =
            jsonDecode(utf8.decode(update.bodyBytes)) as Map<String, dynamic>;
        expect(body['visibility'], 'private');
        expect(body['transparency'], 'transparent');
        expect(body['reminders'], {
          'useDefault': false,
          'overrides': [
            {'method': 'popup', 'minutes': 17},
          ],
        });
        expect(body['extendedProperties'], {
          'private': {'private-key': 'private-value'},
        });
        expect(body['attendees'], [
          {
            'email': 'attendee@example.com',
            'responseStatus': 'accepted',
            'optional': true,
            'comment': 'Keep response',
          },
        ]);
        expect(body['location'], isNull);
        expect(body['description'], isNull);
        expect(update.url.queryParameters['sendUpdates'], 'none');
      },
    );

    test(
      'clears reviewed attendees without restoring removed invitees',
      () async {
        final account = await _seedCalendarAccount(metadataRepository);
        final item = await _seedCalendarEvent(metadataRepository, account);
        signInAdapter.headerQueue.add(_authHeaders());
        httpClient.responses
          ..add(_eventResponse())
          ..add(_eventResponse());
        final result = await client.updateEvent(
          CalendarEventUpdateRequest(
            accountId: account.id,
            eventItemUuid: item.itemUuid,
            reviewedEtag: '"calendar-version-1"',
            draft: _draft().copyWith(attendees: []),
          ),
        );
        expect(result.ok, isTrue);
        final body =
            jsonDecode(utf8.decode(httpClient.requests.last.bodyBytes))
                as Map<String, dynamic>;
        expect(body['attendees'], isEmpty);
      },
    );

    test('resolves named-zone wall time independently of device timezone', () {
      final payload = jsonDecode(
        jsonEncode(
          googleCalendarEventPayload(
            _draft().copyWith(
              startTime: '2026-06-25T09:00:00',
              endTime: '2026-06-25T09:30:00',
              timeZone: 'America/New_York',
            ),
          ),
        ),
      );
      expect((payload['start'] as Map)['dateTime'], '2026-06-25T13:00:00.000Z');
      expect((payload['end'] as Map)['dateTime'], '2026-06-25T13:30:00.000Z');
      final explicit = jsonDecode(
        jsonEncode(
          googleCalendarEventPayload(
            _draft().copyWith(timeZone: 'America/New_York'),
          ),
        ),
      );
      expect(
        (explicit['start'] as Map)['dateTime'],
        '2026-06-25T07:00:00.000Z',
      );
    });

    test('preserves accepted fixed-offset and UTC wall-time contexts', () {
      for (final entry in [('+02:00', '07'), ('Z', '09'), ('UTC', '09')]) {
        final payload =
            jsonDecode(
                  jsonEncode(
                    googleCalendarEventPayload(
                      _draft().copyWith(
                        startTime: '2026-06-25T09:00:00',
                        endTime: '2026-06-25T09:30:00',
                        timeZone: entry.$1,
                      ),
                    ),
                  ),
                )
                as Map;
        expect(
          (payload['start'] as Map)['dateTime'],
          '2026-06-25T${entry.$2}:00:00.000Z',
        );
      }
      final payload =
          jsonDecode(
                jsonEncode(
                  googleCalendarEventPayload(
                    _draft().copyWith(
                      startTime: '2026-06-25T09:00:00+02',
                      endTime: '2026-06-25T09:30:00+02',
                      timeZone: 'America/New_York',
                    ),
                  ),
                ),
              )
              as Map;
      expect((payload['start'] as Map)['dateTime'], '2026-06-25T07:00:00.000Z');
    });

    test('rejects DST gaps and overlaps before provider dispatch', () async {
      final account = await _seedCalendarAccount(
        metadataRepository,
        grantedScopes: _createScopes,
      );
      for (final date in ['2026-03-08T02:10:00', '2026-11-01T01:10:00']) {
        final result = await client.createEvent(
          CalendarEventCreateRequest(
            accountId: account.id,
            draft: _draft().copyWith(
              startTime: date,
              endTime: date.replaceFirst(':10:', ':40:'),
              timeZone: 'America/New_York',
            ),
          ),
        );
        expect(result.errorType, CalendarWriteErrorType.invalidPayload);
      }
      expect(httpClient.requests, isEmpty);
      expect(signInAdapter.authorizationRequests, isEmpty);
    });

    for (final alias in [null, googleCalendarIdAlias('calendar-primary')]) {
      test(
        'event-only write grant refuses create before auth (alias: ${alias != null})',
        () async {
          final account = await _seedCalendarAccount(metadataRepository);
          final result = await client.createEvent(
            CalendarEventCreateRequest(
              accountId: account.id,
              draft: _draft(),
              calendarIdAlias: alias,
            ),
          );
          expect(result.errorType, CalendarWriteErrorType.scopeMissing);
          expect(
            result.missingOperation,
            GoogleConnectorOperation.calendarListRead,
          );
          expect(result.affectedAccountRef, account.accountUuid);
          expect(result.preDispatchRefusal, isNotNull);
          expect(signInAdapter.authorizationRequests, isEmpty);
          expect(httpClient.requests, isEmpty);
        },
      );
    }

    test(
      'a reused row ID cannot replace the Calendar account selected for create',
      () async {
        final account = await _seedCalendarAccount(
          metadataRepository,
          grantedScopes: _createScopes,
        );
        const selectedRef = '2a6025ce-5fe6-4248-b141-961f10f1eb4b';
        final result = await client.createEvent(
          CalendarEventCreateRequest(
            accountId: account.id,
            accountRef: selectedRef,
            draft: _draft(),
          ),
        );
        expect(result.errorType, CalendarWriteErrorType.notConnected);
        expect(result.affectedAccountRef, selectedRef);
        expect(result.preDispatchRefusal, isNotNull);
        expect(signInAdapter.authorizationRequests, isEmpty);
        expect(httpClient.requests, isEmpty);
      },
    );

    test(
      'typed token scope loss identifies discovery after stored grant passes',
      () async {
        final account = await _seedCalendarAccount(
          metadataRepository,
          grantedScopes: _createScopes,
        );
        signInAdapter.authorizationFailure = const GoogleConnectorAuthException(
          type: GoogleConnectorAuthErrorType.scopeMissing,
          requiredScopes: _createScopes,
          missingScopes: [
            google_calendar.CalendarApi.calendarCalendarlistReadonlyScope,
          ],
        );
        final result = await client.createEvent(
          CalendarEventCreateRequest(accountId: account.id, draft: _draft()),
        );
        expect(result.errorType, CalendarWriteErrorType.scopeMissing);
        expect(
          result.missingOperation,
          GoogleConnectorOperation.calendarListRead,
        );
        expect(result.affectedAccountRef, account.accountUuid);
        expect(
          signInAdapter.authorizationRequests.single.promptIfNecessary,
          isFalse,
        );
        expect(httpClient.requests, isEmpty);
      },
    );

    test(
      'discovery provider denial does not become a scope recovery',
      () async {
        final account = await _seedCalendarAccount(
          metadataRepository,
          grantedScopes: _createScopes,
        );
        signInAdapter.headerQueue.add(_authHeaders());
        httpClient.responses.add(
          _jsonResponse({
            'error': {
              'code': 403,
              'message': 'denied',
              'errors': [
                {'reason': 'forbidden'},
              ],
            },
          }, statusCode: 403),
        );
        final result = await client.createEvent(
          CalendarEventCreateRequest(accountId: account.id, draft: _draft()),
        );
        expect(result.errorType, CalendarWriteErrorType.providerDenied);
        expect(result.missingOperation, isNull);
        expect(httpClient.requests.single.method, 'GET');
        expect(
          signInAdapter.authorizationRequests.single.promptIfNecessary,
          isFalse,
        );
      },
    );

    test('fails before auth when Calendar write scope is missing', () async {
      final account = await _seedCalendarAccount(
        metadataRepository,
        grantedScopes: const [
          google_calendar.CalendarApi.calendarEventsReadonlyScope,
        ],
      );

      final validation = await client.validateCreate(
        CalendarEventCreateRequest(accountId: account.id, draft: _draft()),
      );
      final result = await client.createEvent(
        CalendarEventCreateRequest(accountId: account.id, draft: _draft()),
      );

      expect(validation.ok, isFalse);
      expect(validation.errorType, CalendarWriteErrorType.scopeMissing);
      expect(result.ok, isFalse);
      expect(result.errorType, CalendarWriteErrorType.scopeMissing);
      expect(
        result.missingOperation,
        GoogleConnectorOperation.calendarEventsWrite,
      );
      expect(signInAdapter.authorizationRequests, isEmpty);
      expect(httpClient.requests, isEmpty);
    });
  });
}

AgentCalendarEventDraft _draft({String title = 'Private planning review'}) {
  return AgentCalendarEventDraft(
    title: title,
    startTime: '2026-06-25T09:00:00+02:00',
    endTime: '2026-06-25T09:30:00+02:00',
    timeZone: 'Europe/Warsaw',
    location: 'Room 42',
    attendees: const ['attendee@example.com'],
    description: 'Private agenda',
    calendarTargetAlias: googleCalendarIdAlias('calendar-primary'),
    status: AgentCalendarEventDraftStatus.ready,
  );
}

const _createScopes = [
  google_calendar.CalendarApi.calendarEventsScope,
  google_calendar.CalendarApi.calendarCalendarlistReadonlyScope,
];

Future<ConnectorAccount> _seedCalendarAccount(
  ConnectorMetadataRepository repository, {
  List<String>? grantedScopes,
}) {
  return repository.upsertAccount(
    provider: ConnectorProviderType.googleCalendar.storageValue,
    providerAccountIdHash: _calendarIdentity.providerAccountIdHash,
    displayEmail: 'calendar@example.com',
    displayName: 'Calendar Account',
    grantedScopes:
        grantedScopes ??
        GoogleConnectorOperation.calendarEventsWrite.requiredScopes,
  );
}

Future<ConnectorItem> _seedCalendarEvent(
  ConnectorMetadataRepository repository,
  ConnectorAccount account,
) {
  const calendarId = 'calendar-primary';
  return repository.upsertItem(
    itemUuid: 'calendar-event-1',
    accountId: account.id,
    provider: ConnectorProviderType.googleCalendar.storageValue,
    itemType: ConnectorItemKind.event.storageValue,
    providerItemIdHash: _calendarItemHash(
      kind: ConnectorItemKind.event,
      scope: 'item',
      value: 'provider-event-1',
    ),
    providerItemId: 'provider-event-1',
    parentProviderItemId: calendarId,
    parentProviderItemIdHash: _calendarItemHash(
      kind: ConnectorItemKind.event,
      scope: 'parent',
      value: calendarId,
    ),
    title: 'Private planning review',
    snippet: 'Private planning review',
    versionToken: '"calendar-version-1"',
    metadata: {
      'calendarIdAlias': googleCalendarIdAlias(calendarId),
      'startTime': '2026-06-25T09:00:00+02:00',
      'endTime': '2026-06-25T09:30:00+02:00',
      'timeZone': 'Europe/Warsaw',
      'attendeeCount': 1,
      'locationSummary': 'Room 42',
    },
  );
}

http.StreamedResponse _eventResponse({
  String summary = 'Private planning review',
  String etag = '"calendar-version-1"',
  String id = 'provider-event-1',
  String status = 'confirmed',
}) {
  return _jsonResponse({
    'id': id,
    'etag': etag,
    'status': status,
    'summary': summary,
    'description': 'Should not be requested back',
    'location': 'Room 42',
    'visibility': 'default',
    'start': {
      'dateTime': '2026-06-25T09:00:00+02:00',
      'timeZone': 'Europe/Warsaw',
    },
    'end': {
      'dateTime': '2026-06-25T09:30:00+02:00',
      'timeZone': 'Europe/Warsaw',
    },
    'updated': '2026-06-24T12:00:00Z',
    'attendees': [
      {'email': 'attendee@example.com', 'responseStatus': 'needsAction'},
    ],
  });
}

String _calendarItemHash({
  required ConnectorItemKind kind,
  required String scope,
  required String value,
}) {
  return sha256
      .convert(
        utf8.encode(
          'connector_metadata_v1:'
          '${ConnectorProviderType.googleCalendar.storageValue}:'
          '${kind.storageValue}:$scope:$value',
        ),
      )
      .toString();
}

Map<String, String> _authHeaders() {
  return const {'Authorization': 'Bearer calendar-write-token'};
}

class _FakeGoogleSignInAdapter implements GoogleConnectorSignInAdapter {
  GoogleConnectorAuthException? authorizationFailure;
  final headerQueue = <Map<String, String>?>[];
  final authorizationRequests = <_AuthorizationRequest>[];

  @override
  GoogleConnectorSignInIdentity? get currentIdentity => _calendarIdentity;

  @override
  Future<void> initialize({String? clientId, String? serverClientId}) async {}

  @override
  bool supportsAuthenticate() => false;

  @override
  Future<GoogleConnectorSignInIdentity> authenticate({
    required List<String> scopeHint,
  }) {
    throw StateError('interactive auth not expected');
  }

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
    String? expectedProviderAccountIdHash,
  }) async {
    authorizationRequests.add(
      _AuthorizationRequest(
        scopes: List.unmodifiable(scopes),
        promptIfNecessary: promptIfNecessary,
      ),
    );
    final failure = authorizationFailure;
    if (failure != null) throw failure;
    if (headerQueue.isEmpty) return null;
    return headerQueue.removeAt(0);
  }

  @override
  Future<void> disconnect() async {}
}

class _AuthorizationRequest {
  const _AuthorizationRequest({
    required this.scopes,
    required this.promptIfNecessary,
  });

  final List<String> scopes;
  final bool promptIfNecessary;
}

class _QueueHttpClient extends http.BaseClient {
  final responses = <http.StreamedResponse>[];
  final requests = <_CapturedRequest>[];
  Object? Function(http.BaseRequest request)? failure;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final bodyBytes = await request.finalize().fold<List<int>>(
      <int>[],
      (previous, chunk) => previous..addAll(chunk),
    );
    requests.add(
      _CapturedRequest(
        method: request.method,
        url: request.url,
        bodyBytes: bodyBytes,
        headers: request.headers.map(
          (key, value) => MapEntry(key.toLowerCase(), value),
        ),
      ),
    );
    final error = failure?.call(request);
    if (error != null) throw error;
    if (responses.isEmpty) return _jsonResponse(const {});
    return responses.removeAt(0);
  }
}

class _CapturedRequest {
  const _CapturedRequest({
    required this.method,
    required this.url,
    required this.bodyBytes,
    required this.headers,
  });

  final String method;
  final Uri url;
  final List<int> bodyBytes;
  final Map<String, String> headers;
}

http.StreamedResponse _jsonResponse(
  Map<String, dynamic> body, {
  int statusCode = 200,
}) {
  return http.StreamedResponse(
    Stream.value(utf8.encode(jsonEncode(body))),
    statusCode,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

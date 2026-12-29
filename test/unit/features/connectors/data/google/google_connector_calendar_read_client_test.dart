// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_account_service.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_read_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_client_factory.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_repository.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';

import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../../helpers/fake_connector_secure_account_store.dart';
import '../../../../../helpers/test_database.dart';

const _calendarIdentity = GoogleConnectorSignInIdentity(
  id: 'calendar-account-1',
  email: 'calendar@example.com',
);

void main() {
  group('GoogleCalendarReadClient', () {
    late _FakeGoogleSignInAdapter signInAdapter;
    late _QueueHttpClient httpClient;
    late GoogleCalendarReadClient client;

    setUp(() {
      signInAdapter = _FakeGoogleSignInAdapter();
      httpClient = _QueueHttpClient();
      final factory = GoogleConnectorClientFactory(
        signInAdapter: signInAdapter,
        httpClientFactory: () => httpClient,
      );
      client = GoogleCalendarReadClient(factory);
    });

    test(
      'lists calendars and events with readonly scope and metadata fields',
      () async {
        signInAdapter.headerQueue.add({
          'Authorization': 'Bearer calendar-token',
        });
        httpClient.responses
          ..add(
            _jsonResponse({
              'items': [
                {
                  'id': 'primary-calendar-id',
                  'primary': true,
                  'accessRole': 'owner',
                  'timeZone': 'Europe/Warsaw',
                  'summary': 'Ignored calendar name',
                },
              ],
            }),
          )
          ..add(
            _jsonResponse({
              'nextPageToken': 'events-page-2',
              'items': [
                {
                  'id': 'calendar-event-1',
                  'status': 'confirmed',
                  'summary': 'Planning Review',
                  'description': 'Description must not be mapped',
                  'location': 'Room 4',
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
                    {
                      'email': 'private.attendee@example.test',
                      'responseStatus': 'accepted',
                    },
                    {
                      'email': 'second.attendee@example.test',
                      'responseStatus': 'needsAction',
                    },
                  ],
                },
              ],
            }),
          );

        final result = await client.listEvents(
          _request(
            startTime: DateTime.utc(2026, 6, 25),
            endTime: DateTime.utc(2026, 6, 26),
            maxResults: 5,
          ),
        );

        expect(result.hasMore, isTrue);
        expect(result.calendars, hasLength(1));
        expect(
          result.calendars.single.calendarIdAlias,
          googleCalendarIdAlias('primary-calendar-id'),
        );
        expect(result.events, hasLength(1));
        final event = result.events.single;
        expect(event.providerEventId, 'calendar-event-1');
        expect(event.providerCalendarId, 'primary-calendar-id');
        expect(event.calendarIdAlias, result.calendars.single.calendarIdAlias);
        expect(event.title, 'Planning Review');
        expect(event.snippet, 'Planning Review');
        expect(event.locationSummary, 'Room 4');
        expect(event.startTime, DateTime.utc(2026, 6, 25, 7));
        expect(event.endTime, DateTime.utc(2026, 6, 25, 7, 30));
        expect(event.timeZone, 'Europe/Warsaw');
        expect(event.attendeeCount, 2);

        expect(signInAdapter.authorizationRequests.single.scopes, [
          google_calendar.CalendarApi.calendarEventsReadonlyScope,
          google_calendar.CalendarApi.calendarCalendarlistReadonlyScope,
        ]);
        expect(
          signInAdapter.authorizationRequests.single.scopes,
          isNot(contains(google_calendar.CalendarApi.calendarEventsScope)),
        );

        final calendarListQuery = httpClient.requests[0].url.queryParameters;
        expect(httpClient.requests[0].url.path, endsWith('/calendarList'));
        expect(calendarListQuery['minAccessRole'], 'reader');
        expect(calendarListQuery['showDeleted'], 'false');
        expect(calendarListQuery['showHidden'], 'false');
        expect(calendarListQuery['fields'], isNot(contains('summary')));

        final eventQuery = httpClient.requests[1].url.queryParameters;
        expect(httpClient.requests[1].url.path, endsWith('/events'));
        expect(eventQuery['singleEvents'], 'true');
        expect(eventQuery['showDeleted'], 'false');
        expect(eventQuery['orderBy'], 'startTime');
        expect(eventQuery['maxAttendees'], '50');
        expect(eventQuery['timeMin'], '2026-06-25T00:00:00.000Z');
        expect(eventQuery['timeMax'], '2026-06-26T00:00:00.000Z');
        expect(eventQuery['fields'], contains('attendees(responseStatus)'));
        expect(eventQuery['fields'], isNot(contains('description')));
        expect(eventQuery['fields'], isNot(contains('attendees/email')));

        final metadataJson = jsonEncode(event.toSyncItem().metadata);
        expect(metadataJson, isNot(contains('Description must not be mapped')));
        expect(metadataJson, isNot(contains('private.attendee@example.test')));
        expect(metadataJson, isNot(contains('primary-calendar-id')));
      },
    );

    test(
      'fresh read consent lets passive listing discover calendars and events',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final metadata = ConnectorMetadataRepository(db);
        final issuer = _FreshConsentSignInAdapter();
        final requests = <http.Request>[];
        final factory = GoogleConnectorClientFactory(
          signInAdapter: issuer,
          httpClientFactory: () => MockClient((request) async {
            requests.add(request);
            final bearer = request.headers['authorization'];
            return _freshCalendarResponse(
              request,
              issuer.grantsByBearer[bearer],
            );
          }),
        );
        addTearDown(factory.dispose);
        final service = GoogleConnectorAccountService(
          clientFactory: factory,
          metadataRepository: metadata,
          connectorRepository: ConnectorRepositoryImpl(
            db,
            metadata: metadata,
            secureAccountStore: FakeConnectorSecureAccountStore(),
          ),
          now: () => DateTime.utc(2026, 6, 25),
        );
        final accounts = await service.connect();
        final calendar = accounts.singleWhere(
          (account) => account.provider == ConnectorProviderType.googleCalendar,
        );
        final row = (await metadata.getAccount(calendar.id))!;
        final request = GoogleCalendarReadRequest(
          account: ConnectorMetadataSyncAccount(
            id: row.id,
            accountUuid: row.accountUuid,
            providerAccountIdHash: row.providerAccountIdHash,
            provider: calendar.provider,
            grantedScopes: decodeConnectorScopes(row.grantedScopesJson),
          ),
          startTime: DateTime.utc(2026, 6, 25),
          endTime: DateTime.utc(2026, 6, 26),
          maxResults: 5,
          cancellationToken: ConnectorMetadataSyncCancellationToken(),
        );

        final GoogleCalendarReadResult result;
        try {
          result = await GoogleCalendarReadClient(factory).listEvents(request);
        } finally {
          expect(requests, isNotEmpty, reason: 'Must reach provider discovery');
          expect(requests.first.url.path, _freshCalendarDiscoveryPath);
          expect(
            requests.map((request) => request.method),
            everyElement('GET'),
          );
          expect(issuer.authenticationCount, 1);
          expect(
            issuer.authorizationRequests.map(
              (request) => request.promptIfNecessary,
            ),
            [true, false],
          );
          expect(issuer.grantsByBearer, hasLength(2));
          expect(
            requests.map((request) => request.headers['authorization']),
            everyElement(issuer.grantsByBearer.keys.last),
          );
          for (final grants in issuer.grantsByBearer.values) {
            expect(grants, contains(_calendarEventReadScope));
            expect(
              grants,
              isNot(
                anyOf(
                  contains(google_calendar.CalendarApi.calendarEventsScope),
                  contains(google_calendar.CalendarApi.calendarScope),
                ),
              ),
            );
          }
        }

        expect(requests.map((request) => request.url.path), [
          _freshCalendarDiscoveryPath,
          _freshCalendarEventsPath,
        ]);
        expect(
          result.calendars.single.calendarIdAlias,
          googleCalendarIdAlias('fresh-calendar'),
        );
        expect(result.events.single.providerEventId, 'fresh-event');
        expect(
          result.events.single.calendarIdAlias,
          result.calendars.single.calendarIdAlias,
        );
      },
    );

    test('lists busy intervals without event details or attendees', () async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer calendar-token'});
      final calendarAlias = googleCalendarIdAlias('primary-calendar-id');
      httpClient.responses
        ..add(
          _jsonResponse({
            'items': [
              {
                'id': 'primary-calendar-id',
                'primary': true,
                'timeZone': 'Europe/Warsaw',
              },
              {'id': 'secondary-calendar-id', 'primary': false},
            ],
          }),
        )
        ..add(
          _jsonResponse({
            'items': [
              {
                'id': 'busy-event-1',
                'status': 'confirmed',
                'summary': 'Should not be requested',
                'location': 'Should not be requested',
                'start': {'dateTime': '2026-06-25T10:00:00+02:00'},
                'end': {'dateTime': '2026-06-25T11:00:00+02:00'},
              },
              {
                'id': 'free-event-1',
                'status': 'confirmed',
                'transparency': 'transparent',
                'start': {'dateTime': '2026-06-25T12:00:00+02:00'},
                'end': {'dateTime': '2026-06-25T13:00:00+02:00'},
              },
            ],
          }),
        );

      final result = await client.listBusy(
        GoogleCalendarBusyRequest(
          account: _request(
            startTime: DateTime.utc(2026, 6, 25),
            endTime: DateTime.utc(2026, 6, 26),
          ).account,
          startTime: DateTime.utc(2026, 6, 25),
          endTime: DateTime.utc(2026, 6, 26),
          maxBusyIntervals: 10,
          cancellationToken: ConnectorMetadataSyncCancellationToken(),
          calendarIdAliases: {calendarAlias},
        ),
      );

      expect(result.calendars, hasLength(1));
      expect(result.calendars.single.calendarIdAlias, calendarAlias);
      expect(result.intervals, hasLength(1));
      expect(result.intervals.single.calendarIdAlias, calendarAlias);
      expect(result.intervals.single.startTime, DateTime.utc(2026, 6, 25, 8));
      expect(result.intervals.single.endTime, DateTime.utc(2026, 6, 25, 9));
      expect(result.intervals.single.isAllDay, isFalse);

      final eventQuery = httpClient.requests[1].url.queryParameters;
      expect(eventQuery['fields'], contains('start'));
      expect(eventQuery['fields'], contains('end'));
      expect(eventQuery['fields'], contains('transparency'));
      expect(eventQuery['fields'], isNot(contains('summary')));
      expect(eventQuery['fields'], isNot(contains('location')));
      expect(eventQuery['fields'], isNot(contains('description')));
      expect(eventQuery['fields'], isNot(contains('attendees')));
    });

    test(
      'legacy event-read grant refuses before authorization or discovery',
      () async {
        await expectLater(
          client.listEvents(
            _request(
              startTime: DateTime.utc(2026, 6, 25),
              endTime: DateTime.utc(2026, 6, 26),
              grantedScopes: const [_calendarEventReadScope],
            ),
          ),
          throwsA(
            isA<ConnectorMetadataSyncException>().having(
              (error) => error.type,
              'type',
              ConnectorMetadataSyncErrorType.scopeMissing,
            ),
          ),
        );

        expect(signInAdapter.authorizationRequests, isEmpty);
        expect(httpClient.requests, isEmpty);
      },
    );

    test('maps all-day private events without visible details', () {
      final calendar = GoogleCalendarSummary(
        providerCalendarId: 'calendar-1',
        calendarIdAlias: googleCalendarIdAlias('calendar-1'),
        primary: true,
        timeZone: 'Europe/Warsaw',
      );
      final event = googleCalendarEventMetadataFromApi(
        calendar: calendar,
        event: google_calendar.Event(
          id: 'event-1',
          etag: '"reviewed-etag"',
          summary: 'Private title',
          location: 'Private room',
          visibility: 'private',
          start: google_calendar.EventDateTime(date: DateTime.utc(2026, 6, 25)),
          end: google_calendar.EventDateTime(date: DateTime.utc(2026, 6, 26)),
          updated: DateTime.utc(2026, 6, 24, 12),
        ),
      );

      expect(event, isNotNull);
      expect(event!.toSyncItem().versionToken, '"reviewed-etag"');
      expect(event.title, isNull);
      expect(event.snippet, isNull);
      expect(event.locationSummary, isNull);
      expect(event.isAllDay, isTrue);
      expect(event.startTime, DateTime.utc(2026, 6, 24, 22));
      expect(event.endTime, DateTime.utc(2026, 6, 25, 22));
      expect(event.timeZone, 'Europe/Warsaw');
    });

    test('all-day busy bounds follow calendar midnight across DST', () {
      final calendar = GoogleCalendarSummary(
        providerCalendarId: 'calendar-1',
        calendarIdAlias: googleCalendarIdAlias('calendar-1'),
        primary: true,
        timeZone: 'Europe/Zagreb',
      );
      for (final entry in [(3, 29, 23), (10, 25, 25)]) {
        final interval = googleCalendarBusyIntervalFromApi(
          calendar: calendar,
          event: google_calendar.Event(
            start: google_calendar.EventDateTime(
              date: DateTime.utc(2026, entry.$1, entry.$2),
            ),
            end: google_calendar.EventDateTime(
              date: DateTime.utc(2026, entry.$1, entry.$2 + 1),
            ),
          ),
        )!;
        expect(
          interval.endTime.difference(interval.startTime).inHours,
          entry.$3,
        );
        expect(
          interval.startTime,
          DateTime.utc(2026, entry.$1, entry.$2 - 1, entry.$1 == 3 ? 23 : 22),
        );
        expect(interval.isAllDay, isTrue);
      }
    });

    test(
      'busy lookup follows event pages without requesting content',
      () async {
        signInAdapter.headerQueue.add({
          'Authorization': 'Bearer calendar-token',
        });
        httpClient.responses
          ..add(
            _jsonResponse({
              'items': [
                {'id': 'calendar-1', 'timeZone': 'Europe/Zagreb'},
              ],
            }),
          )
          ..add(
            _jsonResponse({
              'nextPageToken': 'page-two',
              'items': [for (var i = 0; i < 50; i++) _busyEvent(i)],
            }),
          )
          ..add(
            _jsonResponse({
              'items': [_busyEvent(50)],
            }),
          );
        final result = await client.listBusy(_busyRequest());
        expect(result.intervals, hasLength(51));
        expect(result.hasMore, isFalse);
        expect(
          httpClient.requests.last.url.queryParameters['pageToken'],
          'page-two',
        );
        for (final request in httpClient.requests.skip(1)) {
          expect(
            request.url.queryParameters['fields'],
            'items(id,status,start,end,transparency),nextPageToken',
          );
        }
      },
    );

    test('busy lookup refuses incomplete coverage at interval bound', () async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer calendar-token'});
      httpClient.responses
        ..add(
          _jsonResponse({
            'items': [
              {'id': 'calendar-1'},
            ],
          }),
        )
        ..add(
          _jsonResponse({
            'nextPageToken': 'page-two',
            'items': [_busyEvent(1)],
          }),
        );
      await expectLater(
        client.listBusy(_busyRequest(maxBusyIntervals: 1)),
        throwsA(isA<ConnectorMetadataSyncException>()),
      );
      expect(httpClient.requests, hasLength(2));
    });

    test(
      'busy lookup bounds empty provider pages and refuses partial discovery',
      () async {
        signInAdapter.headerQueue.add({
          'Authorization': 'Bearer calendar-token',
        });
        httpClient.responses
          ..add(
            _jsonResponse({
              'items': [
                {'id': 'calendar-1'},
              ],
            }),
          )
          ..addAll(
            List.generate(
              20,
              (i) => _jsonResponse({'nextPageToken': 'page-$i', 'items': []}),
            ),
          );
        await expectLater(
          client.listBusy(_busyRequest()),
          throwsA(isA<ConnectorMetadataSyncException>()),
        );
        expect(httpClient.requests.length, lessThanOrEqualTo(21));
      },
    );

    test('busy lookup refuses incomplete calendar discovery', () async {
      signInAdapter.headerQueue.add({'Authorization': 'Bearer calendar-token'});
      httpClient.responses.add(
        _jsonResponse({
          'nextPageToken': 'more-calendars',
          'items': [
            for (var i = 0; i < 50; i++) {'id': 'calendar-$i'},
          ],
        }),
      );
      await expectLater(
        client.listBusy(_busyRequest()),
        throwsA(isA<ConnectorMetadataSyncException>()),
      );
      expect(httpClient.requests, hasLength(1));
    });

    test(
      'incomplete busy coverage fails with kernel diagnostics and no slots',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final metadata = ConnectorMetadataRepository(db);
        final runs = AgentRunRepository(db);
        await metadata.upsertAccount(
          provider: ConnectorProviderType.googleCalendar.storageValue,
          providerAccountIdHash: _calendarIdentity.providerAccountIdHash,
          grantedScopes: const [
            google_calendar.CalendarApi.calendarEventsReadonlyScope,
            google_calendar.CalendarApi.calendarCalendarlistReadonlyScope,
          ],
        );
        final run = await runs.createRun(query: 'test', title: 'test');
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final kernel = AgentCapabilityKernel(
          [
            AgentFindCalendarAvailabilityCapability(
              metadataRepository: metadata,
              calendarReadClient: client,
            ),
          ],
          runRepository: runs,
          permissionService: AgentPermissionService(runs),
        );
        signInAdapter.headerQueue.add({
          'Authorization': 'Bearer calendar-token',
        });
        httpClient.responses
          ..add(
            _jsonResponse({
              'items': [
                {'id': 'calendar-private-sentinel'},
              ],
            }),
          )
          ..addAll(
            List.generate(
              20,
              (i) => _jsonResponse({
                'nextPageToken': 'page-private-sentinel-$i',
                'items': [],
              }),
            ),
          );
        final result = await kernel.execute(
          AgentCapabilityCall(
            run: run,
            name: 'agent_connector_find_calendar_availability',
            arguments: {
              'start_time': '2026-06-25T00:00:00Z',
              'end_time': '2026-06-26T00:00:00Z',
              'duration_minutes': 30,
            },
            executionScope: AgentCapabilityExecutionScope(
              runtimeTier: AgentCapabilityTier.agent,
              advertisedCapabilityNames: const {
                'agent_connector_find_calendar_availability',
              },
            ),
          ),
        );
        expect(result.hasError, isTrue);
        expect(result.data['candidate_slots'], isNull);
        expect(result.data['error_type'], 'provider_error');
        expect(
          logs.join('\n'),
          contains('event=agent.capability_execution.failed'),
        );
        expect(
          logs.join('\n'),
          contains('errorCode=connector_metadata_sync_provider_error'),
        );
        expect(
          logs.join('\n'),
          contains('reason=incomplete_calendar_coverage'),
        );
        expect(logs.join('\n'), contains('errorType=ApplicationError'));
        expect(logs.join('\n'), isNot(contains('private-sentinel')));
      },
    );

    test('normalizes aliases and display text safely', () {
      expect(
        normalizeGoogleCalendarAlias('  ${googleCalendarIdAlias('cal-1')}  '),
        googleCalendarIdAlias('cal-1'),
      );
      expect(normalizeGoogleCalendarAlias('primary'), isNull);
      expect(normalizeGoogleCalendarAlias(42), isNull);
      expect(
        normalizeGoogleCalendarDisplayText(
          ' Planning\r\nReview\tRoom ',
          maxChars: 80,
        ),
        'Planning Review Room',
      );
      expect(
        normalizeGoogleCalendarDisplayText('Bearer ya29.private', maxChars: 80),
        isNull,
      );
    });
  });
}

GoogleCalendarReadRequest _request({
  required DateTime startTime,
  required DateTime endTime,
  int maxResults = 10,
  String? calendarIdAlias,
  List<String> grantedScopes = const [
    google_calendar.CalendarApi.calendarEventsReadonlyScope,
    google_calendar.CalendarApi.calendarCalendarlistReadonlyScope,
  ],
}) {
  return GoogleCalendarReadRequest(
    account: ConnectorMetadataSyncAccount(
      id: 1,
      accountUuid: 'account-calendar',
      providerAccountIdHash: _calendarIdentity.providerAccountIdHash,
      provider: ConnectorProviderType.googleCalendar,
      grantedScopes: grantedScopes,
    ),
    startTime: startTime,
    endTime: endTime,
    maxResults: maxResults,
    cancellationToken: ConnectorMetadataSyncCancellationToken(),
    calendarIdAlias: calendarIdAlias,
  );
}

class _FakeGoogleSignInAdapter implements GoogleConnectorSignInAdapter {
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
    if (headerQueue.isEmpty) return null;
    return headerQueue.removeAt(0);
  }

  @override
  Future<void> disconnect() async {}
}

class _FreshConsentSignInAdapter extends _FakeGoogleSignInAdapter {
  int authenticationCount = 0;
  final _consentedScopes = <String>{};
  final grantsByBearer = <String, Set<String>>{};

  @override
  bool supportsAuthenticate() => true;

  @override
  Future<GoogleConnectorSignInIdentity> authenticate({
    required List<String> scopeHint,
  }) async {
    authenticationCount++;
    return _calendarIdentity;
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
    if (promptIfNecessary) _consentedScopes.addAll(scopes);
    if (!_consentedScopes.containsAll(scopes)) return null;
    final bearer = 'Bearer synthetic-calendar-${grantsByBearer.length}';
    grantsByBearer[bearer] = Set.unmodifiable(scopes);
    return {'Authorization': bearer};
  }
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
  final requests = <http.BaseRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    if (responses.isEmpty) return _jsonResponse({'items': const []});
    return responses.removeAt(0);
  }
}

const _freshCalendarDiscoveryPath = '/calendar/v3/users/me/calendarList';
const _freshCalendarEventsPath = '/calendar/v3/calendars/fresh-calendar/events';
const _calendarEventReadScope =
    google_calendar.CalendarApi.calendarEventsReadonlyScope;

http.Response _freshCalendarResponse(
  http.Request request,
  Set<String>? grants,
) {
  final (requiredScope, items) = switch (request.url.path) {
    _freshCalendarDiscoveryPath => (
      google_calendar.CalendarApi.calendarCalendarlistReadonlyScope,
      [
        {'id': 'fresh-calendar', 'primary': true, 'accessRole': 'reader'},
      ],
    ),
    _freshCalendarEventsPath => (
      _calendarEventReadScope,
      [
        {
          'id': 'fresh-event',
          'start': {'dateTime': '2026-06-25T09:00:00Z'},
          'end': {'dateTime': '2026-06-25T10:00:00Z'},
        },
      ],
    ),
    _ => throw StateError('Unexpected synthetic Calendar request'),
  };
  if (grants?.contains(requiredScope) != true) {
    return _calendarApiResponse(403, {
      'error': {
        'code': 403,
        'message': 'Request had insufficient authentication scopes.',
        'status': 'PERMISSION_DENIED',
        'errors': [
          {'domain': 'global', 'reason': 'insufficientPermissions'},
        ],
      },
    });
  }
  return _calendarApiResponse(200, {'items': items});
}

http.Response _calendarApiResponse(int statusCode, Map<String, Object> body) {
  return http.Response(
    jsonEncode(body),
    statusCode,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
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

Map<String, dynamic> _busyEvent(int index) => {
  'id': 'busy-$index',
  'start': {
    'dateTime': DateTime.utc(
      2026,
      6,
      25,
    ).add(Duration(minutes: index * 2)).toIso8601String(),
  },
  'end': {
    'dateTime': DateTime.utc(
      2026,
      6,
      25,
    ).add(Duration(minutes: index * 2 + 1)).toIso8601String(),
  },
};

GoogleCalendarBusyRequest _busyRequest({int maxBusyIntervals = 200}) =>
    GoogleCalendarBusyRequest(
      account: _request(
        startTime: DateTime.utc(2026, 6, 25),
        endTime: DateTime.utc(2026, 6, 26),
      ).account,
      startTime: DateTime.utc(2026, 6, 25),
      endTime: DateTime.utc(2026, 6, 26),
      maxBusyIntervals: maxBusyIntervals,
      cancellationToken: ConnectorMetadataSyncCancellationToken(),
    );

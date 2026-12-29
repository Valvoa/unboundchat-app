// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/hermes/hermes_agent_credentials_client.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_payload.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  final vectors =
      jsonDecode(
            File(
              'protocol/vectors/agent-credentials-v1.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;
  for (final entry in {
    'requests': validateAgentCredentialsRequest,
    'results': validateAgentCredentialsResult,
    'failures': validateAgentCredentialsFailure,
  }.entries) {
    final cases = vectors[entry.key] as Map<String, dynamic>;
    for (final (index, value) in (cases['positive'] as List).indexed) {
      test('shared TS/Dart ${entry.key} positive $index', () {
        expect(
          () => entry.value(Map<String, dynamic>.from(value as Map)),
          returnsNormally,
        );
      });
    }
    for (final (index, value) in (cases['negative'] as List).indexed) {
      test('shared TS/Dart ${entry.key} negative $index', () {
        expect(
          () => entry.value(Map<String, dynamic>.from(value as Map)),
          throwsA(isA<AgentCredentialsException>()),
        );
      });
    }
  }

  late List<(LogEvent, Map<String, LogValue>)> events;
  late List<Map<String, dynamic>> sent;
  late bool encrypted, current;
  late int reads;
  late int appliedMutations;
  String? key;
  AgentCredentialsRequest? send;
  late HermesAgentCredentialsClient client;
  setUp(() {
    events = [];
    sent = [];
    encrypted = true;
    current = true;
    reads = 0;
    appliedMutations = 0;
    key = 'KEY-CANARY-PRIVATE';
    send = null;
    client = HermesAgentCredentialsClient(
      onMutationApplied: () => appliedMutations++,
      request: (body, {requestId}) async {
        sent.add(body);
        return send == null
            ? body['command'] == 'providers'
                  ? {
                      'command': 'providers',
                      'providers': [
                        {
                          'provider': 'openrouter',
                          'auth_types': ['api_key'],
                          'remote_oauth': false,
                          'oauth_unavailable_code': null,
                        },
                      ],
                    }
                  : {'command': body['command'], 'state': 'ok'}
            : await send!(body, requestId: requestId);
      },
      readOpenRouterKey: () async {
        reads++;
        return key;
      },
      encryptedConnectorAvailable: () => encrypted,
      requireCurrent: () {
        if (!current) throw StateError('old_owner');
      },
      diagnostic: (event, {required fields}) {
        events.add((event, fields));
      },
    );
  });
  void expectFailureLog() {
    expect(
      events.last.$1,
      anyOf(
        LogEvents.apiAgentCredentialsFailed,
        LogEvents.apiAgentCredentialsTimedOut,
        LogEvents.apiAgentCredentialsBlocked,
        LogEvents.apiAgentCredentialsDegraded,
        LogEvents.apiAgentCredentialsCancelled,
      ),
    );
    expect(
      events.last.$2.keys,
      containsAll(['errorRuntimeType', 'errorCode', 'reason']),
    );
    expect(
      jsonEncode(events.map((e) => e.$2).toList()),
      isNot(contains('KEY-CANARY')),
    );
    expect(
      jsonEncode(events.map((e) => e.$2).toList()),
      isNot(contains('PRIVATE-URL')),
    );
  }

  test(
    'reuse requires consent before key read and sends exact key only through request',
    () async {
      await expectLater(
        client.useExistingOpenRouterKey(
          consent: false,
          requestId: newAgentCredentialsRequestId(),
        ),
        throwsA(
          isA<AgentCredentialsException>().having(
            (e) => e.failure,
            'reason',
            AgentCredentialsFailure.consentRequired,
          ),
        ),
      );
      expect(reads, 0);
      expect(sent, isEmpty);
      expectFailureLog();
      events.clear();
      await client.useExistingOpenRouterKey(
        consent: true,
        requestId: newAgentCredentialsRequestId(),
      );
      expect(reads, 1);
      expect(sent.last['key'], key);
      expect(sent.first, {'command': 'providers'});
      expect(sent.last['provider'], 'openrouter');
      expect(events.map((e) => e.$1), [
        LogEvents.apiAgentCredentialsStarted,
        LogEvents.apiAgentCredentialsOk,
      ]);
      expect(
        jsonEncode(events.map((e) => e.$2).toList()),
        isNot(contains(key!)),
      );
    },
  );
  test('Simple mode refuses before reading or sending a key', () async {
    encrypted = false;
    await expectLater(
      client.useExistingOpenRouterKey(
        consent: true,
        requestId: newAgentCredentialsRequestId(),
      ),
      throwsA(
        isA<AgentCredentialsException>().having(
          (e) => e.failure,
          'reason',
          AgentCredentialsFailure.encryptedConnectorRequired,
        ),
      ),
    );
    expect(reads, 0);
    expect(sent, isEmpty);
    expectFailureLog();
  });
  test(
    'missing secure key, stale owner and secret-bearing errors are typed and logged without content',
    () async {
      key = null;
      await expectLater(
        client.useExistingOpenRouterKey(
          consent: true,
          requestId: newAgentCredentialsRequestId(),
        ),
        throwsA(
          isA<AgentCredentialsException>().having(
            (e) => e.failure,
            'reason',
            AgentCredentialsFailure.keyMissing,
          ),
        ),
      );
      expectFailureLog();
      current = false;
      await expectLater(
        client.status(),
        throwsA(isA<HermesRuntimeNotReadyException>()),
      );
      expectFailureLog();
      current = true;
      send = (body, {requestId}) async =>
          throw StateError('KEY-CANARY-PRIVATE PRIVATE-URL');
      await expectLater(
        client.status(),
        throwsA(
          isA<AgentCredentialsException>().having(
            (e) => e.failure,
            'reason',
            AgentCredentialsFailure.remoteFailed,
          ),
        ),
      );
      expectFailureLog();
      expect(
        events.last.$2['errorRuntimeType'],
        LogValue.errorType(StateError('')),
      );
      expect(
        events.last.$2['errorCode'],
        LogValue.errorCode(AppErrorCode.agentCredentialsRemoteFailed),
      );
    },
  );
  test('admission-zone stale owner keeps its typed readiness cause', () async {
    final cause = StateError('PRIVATE-ADMISSION-CANARY');
    await expectLater(
      runAgentCredentialsAdmission(() => throw cause, client.status),
      throwsA(
        isA<HermesRuntimeNotReadyException>().having(
          (error) => error.cause,
          'cause',
          same(cause),
        ),
      ),
    );
    expect(sent, isEmpty);
    expect(reads, 0);
    expectFailureLog();
    expect(events.last.$2['reason'], 'runtime_not_ready');
    expect(events.last.$2['errorCode'], AppErrorCode.hermesRuntimeNotReady);
    expect(events.last.$2['errorRuntimeType'], LogValue.errorType(cause));
    expect(
      jsonEncode(events.map((e) => e.$2).toList()),
      isNot(contains('PRIVATE-ADMISSION-CANARY')),
    );
  });
  test(
    'OAuth returns the private URL/code; poll failure and cancel are explicit',
    () async {
      const session = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      send = (body, {requestId}) async => switch (body['command']) {
        'oauth_start' => {
          'command': 'oauth_start',
          'session': session,
          'verification_uri': 'https://example.test/PRIVATE-URL',
          'user_code': 'PRIVATE-CODE',
          'expires_at': 1792800000000,
        },
        'oauth_poll' => {
          'command': 'oauth_poll',
          'session': session,
          'state': 'failed',
          'code': 'credentials_expired',
        },
        _ => {
          'command': 'oauth_cancel',
          'session': session,
          'state': 'cancelled',
          'code': null,
        },
      };
      final start = await client.startOAuth(
        'nous',
        requestId: newAgentCredentialsRequestId(),
      );
      expect(start.verificationUri.toString(), contains('PRIVATE-URL'));
      expect(start.userCode, 'PRIVATE-CODE');
      expect(
        (await client.pollOAuth(session)).failure,
        AgentCredentialsFailure.oauthExpired,
      );
      expectFailureLog();
      expect(
        (await client.cancelOAuth(
          session,
          requestId: newAgentCredentialsRequestId(),
        )).state,
        AgentOAuthState.cancelled,
      );
      expect(
        jsonEncode(events.map((e) => e.$2).toList()),
        isNot(contains('PRIVATE-CODE')),
      );
    },
  );
  test(
    'wrong command/session and secret-bearing extra result fields are refused and logged',
    () async {
      send = (body, {requestId}) async => {'command': 'remove', 'state': 'ok'};
      await expectLater(
        client.setDefault(
          'openrouter',
          requestId: newAgentCredentialsRequestId(),
        ),
        throwsA(isA<AgentCredentialsException>()),
      );
      expectFailureLog();
      send = (body, {requestId}) async => {
        'command': 'status',
        'providers': [],
        'default_provider': null,
        'default_model': null,
        'key': key,
      };
      await expectLater(
        client.status(),
        throwsA(isA<AgentCredentialsException>()),
      );
      expectFailureLog();
      send = (body, {requestId}) async => {
        'command': 'oauth_poll',
        'session': 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        'state': 'pending',
        'code': null,
      };
      await expectLater(
        client.pollOAuth('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'),
        throwsA(isA<AgentCredentialsException>()),
      );
      expectFailureLog();
    },
  );
  for (final stage in ['envelope', 'json', 'payload_shape']) {
    test('credentials decode failure names $stage without content', () async {
      send = (body, {requestId}) async => throw E2eDecodeException(
        stage,
        const FormatException('PRIVATE-WIRE-CANARY'),
      );
      await expectLater(
        client.status(),
        throwsA(isA<AgentCredentialsException>()),
      );
      expect(events.last.$2['decodeStage'], stage);
      expect(events.last.$2['errorCode'], 'agent_credentials_remote_failed');
      expect(
        jsonEncode(events.map((e) => e.$2).toList()),
        isNot(contains('PRIVATE-WIRE-CANARY')),
      );
    });
  }
  test('bad providers reply names its shape decode', () async {
    send = (body, {requestId}) async => {
      'command': 'providers',
      'providers': 'PRIVATE-WIRE-CANARY',
    };
    await expectLater(
      client.providers(),
      throwsA(isA<AgentCredentialsException>()),
    );
    expect(
      events.any(
        (e) =>
            e.$2['stage']?.encoded == 'result_shape' &&
            e.$2['decodeStage']?.encoded == 'shape' &&
            e.$2.containsKey('errorCode'),
      ),
      isTrue,
    );
    expectFailureLog();
  });

  test('timeout stays unknown and logs timedOut', () async {
    send = (body, {requestId}) async => throw TimeoutException('KEY-CANARY');
    await expectLater(
      client.remove('openrouter', requestId: newAgentCredentialsRequestId()),
      throwsA(
        isA<AgentCredentialsException>().having(
          (e) => e.failure,
          'reason',
          AgentCredentialsFailure.timedOut,
        ),
      ),
    );
    expect(events.last.$1, LogEvents.apiAgentCredentialsTimedOut);
    expectFailureLog();
  });
  test('readiness deadline has one domain terminal diagnostic', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    encrypted = false;
    await expectLater(
      client.waitUntilReady(within: const Duration(milliseconds: 1)),
      throwsA(
        isA<AgentCredentialsException>().having(
          (error) => error.failure,
          'failure',
          AgentCredentialsFailure.timedOut,
        ),
      ),
    );
    expect(events, hasLength(2));
    expect(events.first.$1, LogEvents.apiAgentCredentialsStarted);
    expect(events.last.$1, LogEvents.apiAgentCredentialsTimedOut);
    expect(
      events.last.$2['operation'],
      LogValue.name(AgentCredentialOperation.readiness),
    );
    expect(events.last.$2['errorCode']?.encoded, 'provider_timeout');
    expect(
      logs,
      isEmpty,
      reason: 'the injected domain reporter owns diagnostics',
    );
    expectFailureLog();
  });

  test('retired readiness does not emit a generic bounded failure', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    current = false;
    await expectLater(
      client.waitUntilReady(),
      throwsA(isA<HermesRuntimeNotReadyException>()),
    );
    expect(events, hasLength(2));
    expect(events.last.$1, LogEvents.apiAgentCredentialsFailed);
    expect(events.last.$2['errorCode']?.encoded, 'hermes_runtime_not_ready');
    expect(
      logs,
      isEmpty,
      reason: 'the injected domain reporter owns diagnostics',
    );
  });
  for (final diagnostic in {
    AgentCredentialsFailure.keyRejected: (
      LogEvents.apiAgentCredentialsFailed,
      'provider_authentication_failed',
    ),
    AgentCredentialsFailure.unreachable: (
      LogEvents.apiAgentCredentialsDegraded,
      'agent_credentials_unreachable',
    ),
    AgentCredentialsFailure.outcomeUnknown: (
      LogEvents.apiAgentCredentialsDegraded,
      'agent_credentials_outcome_unknown',
    ),
    AgentCredentialsFailure.timedOut: (
      LogEvents.apiAgentCredentialsTimedOut,
      'provider_timeout',
    ),
    AgentCredentialsFailure.cancelled: (
      LogEvents.apiAgentCredentialsCancelled,
      'provider_cancelled',
    ),
    AgentCredentialsFailure.restartFailed: (
      LogEvents.apiAgentCredentialsDegraded,
      'agent_credentials_restart_failed',
    ),
    AgentCredentialsFailure.appliedRestartFailed: (
      LogEvents.apiAgentCredentialsDegraded,
      'agent_credentials_restart_failed',
    ),
    AgentCredentialsFailure.unauthorizedDevice: (
      LogEvents.apiAgentCredentialsBlocked,
      'agent_credentials_unauthorized_device',
    ),
  }.entries) {
    test(
      '${diagnostic.key} has one precise command terminal diagnosis',
      () async {
        send = (body, {requestId}) async =>
            throw AgentCredentialsException(diagnostic.key);
        await expectLater(
          client.status(),
          throwsA(isA<AgentCredentialsException>()),
        );
        expect(events, hasLength(2));
        expect(events.first.$1, LogEvents.apiAgentCredentialsStarted);
        expect(events.last.$1, diagnostic.value.$1);
        expect(events.last.$2['errorCode']?.encoded, diagnostic.value.$2);
        expectFailureLog();
      },
    );
  }
  for (final code in [
    'credentials_model_required',
    'credentials_forbidden',
    'credentials_provider_unsupported',
    'credentials_return_code_required',
    'credentials_external_login_required',
    'credentials_peers_upgrade_required',
    'credentials_rate_limited',
    'credentials_busy',
    'credentials_session_unavailable',
    'credentials_session_lost',
    'credentials_cancelled',
    'credentials_expired',
    'credentials_outcome_unknown',
    'credentials_idempotency_conflict',
    'credentials_timed_out',
    'credentials_invalid_shape',
    'credentials_hermes_failed',
    'KEY-CANARY',
  ]) {
    test('remote $code is a typed, secret-free failure with a log', () async {
      send = (body, {requestId}) async =>
          throw AgentCredentialsException.remote(code);
      await expectLater(
        client.status(),
        throwsA(isA<AgentCredentialsException>()),
      );
      expectFailureLog();
    });
  }
  test(
    'orphan and broadcast credential failures remain visible without a caller',
    () {
      void record(LogEvent event, {required Map<String, LogValue> fields}) {
        events.add((event, fields));
      }

      recordAgentCredentialsReply(
        {'code': 'credentials_expired'},
        remoteError: true,
        diagnostic: record,
      );
      expectFailureLog();
      recordAgentCredentialsReply({
        'state': 'failed',
        'code': 'KEY-CANARY-PRIVATE',
      }, diagnostic: record);
      expectFailureLog();
      recordAgentCredentialsReply({
        'state': 'failed',
        'code': 'credentials_outcome_unknown',
      }, diagnostic: record);
      expect(events.last.$1, LogEvents.apiAgentCredentialsDegraded);
      expect(
        events.last.$2['errorCode']?.encoded,
        'agent_credentials_outcome_unknown',
      );
      recordAgentCredentialsReply({'state': 'ok'}, diagnostic: record);
      expect(events.last.$1, LogEvents.apiAgentCredentialsOk);
    },
  );
  test(
    'all applied mutation commands invalidate status, including restart warnings',
    () async {
      for (final command in [
        'set_api_key',
        'set_default',
        'remove',
        'oauth_poll',
        'oauth_cancel',
      ]) {
        final oauth = command.startsWith('oauth_');
        for (final state in [
          'ok',
          oauth ? 'failed' : 'applied_restart_failed',
        ]) {
          final before = appliedMutations;
          send = (body, {requestId}) async => body['command'] == 'providers'
              ? {
                  'command': 'providers',
                  'providers': [
                    {
                      'provider': 'openrouter',
                      'auth_types': ['api_key'],
                      'remote_oauth': false,
                      'oauth_unavailable_code': null,
                    },
                  ],
                }
              : {
                  'command': command,
                  'state': state,
                  if (oauth) ...{
                    'session': 'ab' * 16,
                    'code': state == 'failed'
                        ? 'credentials_applied_restart_failed'
                        : null,
                  },
                };
          final work = switch (command) {
            'set_api_key' => client.setApiKey(
              provider: 'openrouter',
              key: 'KEY-CANARY-PRIVATE',
              consent: true,
              requestId: newAgentCredentialsRequestId(),
            ),
            'set_default' => client.setDefault(
              'openrouter',
              requestId: newAgentCredentialsRequestId(),
            ),
            'remove' => client.remove(
              'openrouter',
              requestId: newAgentCredentialsRequestId(),
            ),
            'oauth_cancel' => client.cancelOAuth(
              'ab' * 16,
              requestId: newAgentCredentialsRequestId(),
            ),
            _ => client.pollOAuth('ab' * 16),
          };
          if (state == 'applied_restart_failed') {
            await expectLater(work, throwsA(isA<AgentCredentialsException>()));
          } else {
            final result = await work;
            if (state == 'failed') {
              expect(
                (result as AgentOAuthResult).failure,
                AgentCredentialsFailure.restartFailed,
              );
              expectFailureLog();
            }
          }
          expect(appliedMutations, before + 1);
        }
      }
    },
  );

  test(
    'an applied late mutation refreshes before the handoff admission retires',
    () async {
      var admitted = true;
      send = (body, {requestId}) async {
        admitted = false;
        return {'command': body['command'], 'state': 'ok'};
      };
      await expectLater(
        runAgentCredentialsAdmission(
          () {
            if (!admitted) {
              throw const AgentCredentialsException(
                AgentCredentialsFailure.cancelled,
              );
            }
          },
          () => client.setDefault(
            'openrouter',
            requestId: newAgentCredentialsRequestId(),
          ),
        ),
        throwsA(
          isA<AgentCredentialsException>().having(
            (e) => e.failure,
            'failure',
            AgentCredentialsFailure.cancelled,
          ),
        ),
      );
      expect(appliedMutations, 1);
    },
  );

  test('successful credential reply identifies its command', () {
    void record(LogEvent event, {required Map<String, LogValue> fields}) {
      events.add((event, fields));
    }

    recordAgentCredentialsReply({
      'command': 'set_api_key',
      'state': 'ok',
    }, diagnostic: record);
    expect(events.last.$2['command']?.encoded, 'set_api_key');
    recordAgentCredentialsReply({
      'command': 'status',
      'providers': [],
    }, diagnostic: record);
    expect(events.last.$2['command']?.encoded, 'status');
  });

  test(
    'a poll with an unknown timeout logs timedOut rather than failed',
    () async {
      send = (body, {requestId}) async => {
        'command': 'oauth_poll',
        'session': 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        'state': 'failed',
        'code': 'credentials_timed_out',
      };
      final result = await client.pollOAuth('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
      expect(result.failure, AgentCredentialsFailure.timedOut);
      expect(events.last.$1, LogEvents.apiAgentCredentialsTimedOut);
      expectFailureLog();
    },
  );
  test(
    'an older connector receives no key before extension support is proved',
    () async {
      send = (body, {requestId}) async =>
          throw AgentCredentialsException.remote('unsupported_operation');
      await expectLater(
        client.useExistingOpenRouterKey(
          consent: true,
          requestId: newAgentCredentialsRequestId(),
        ),
        throwsA(
          isA<AgentCredentialsException>().having(
            (e) => e.failure,
            'reason',
            AgentCredentialsFailure.unsupportedProvider,
          ),
        ),
      );
      expect(sent, [
        {'command': 'providers'},
      ]);
      expectFailureLog();
    },
  );
  test('non-connector signer and preview cannot inject credential results', () {
    final payload = <String, dynamic>{
      'kind': 'app_v3',
      'operation': 'agent_credentials_v1_result',
      'request_id': 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      'scope': null,
      'body': {
        'command': 'status',
        'providers': [],
        'default_provider': null,
        'default_model': null,
      },
      'preview': null,
    };
    expect(
      () => validateHermesE2ePayload(
        payload,
        sender: 'other',
        endpoint: 'phone',
        connector: 'connector',
        binding: 'gw-test',
      ),
      throwsFormatException,
    );
    payload['preview'] = 'PRIVATE-CODE';
    expect(
      () => validateHermesE2ePayload(
        payload,
        sender: 'connector',
        endpoint: 'phone',
        connector: 'connector',
        binding: 'gw-test',
      ),
      throwsFormatException,
    );
  });
  test(
    'a mutation retry keeps the caller ID after its reply is lost',
    () async {
      final id = newAgentCredentialsRequestId();
      expect(id, matches(RegExp(r'^[a-f0-9]{32}$')));
      expect(newAgentCredentialsRequestId(), isNot(id));
      final ids = <String?>[];
      send = (body, {requestId}) async {
        ids.add(requestId);
        if (ids.length == 1) throw TimeoutException('lost reply');
        return {'command': body['command'], 'state': 'ok'};
      };
      await expectLater(
        client.setDefault('openrouter', requestId: id),
        throwsA(isA<AgentCredentialsException>()),
      );
      expectFailureLog();
      await client.setDefault('openrouter', requestId: id);
      expect(ids, [id, id]);
    },
  );

  test('saved changes with unconfirmed restart are typed and logged', () async {
    send = (body, {requestId}) async => {
      'command': body['command'],
      'state': 'applied_restart_failed',
    };
    await expectLater(
      client.setDefault(
        'openrouter',
        requestId: newAgentCredentialsRequestId(),
      ),
      throwsA(
        isA<AgentCredentialsException>().having(
          (e) => e.failure,
          'failure',
          AgentCredentialsFailure.restartFailed,
        ),
      ),
    );
    expectFailureLog();
    expect(
      events.last.$2['connectorCode']?.encoded,
      'credentials_applied_restart_failed',
    );
    expect(events.last.$2['command']?.encoded, 'set_default');
    expect(
      AgentCredentialsException.remote(
        'credentials_applied_restart_failed',
      ).failure,
      AgentCredentialsFailure.restartFailed,
    );
    recordAgentCredentialsReply({
      'state': 'applied_restart_failed',
    }, diagnostic: (event, {required fields}) => events.add((event, fields)));
    expectFailureLog();
  });

  const failureMap = {
    'credentials_key_rejected': AgentCredentialsFailure.keyRejected,
    'credentials_unreachable': AgentCredentialsFailure.unreachable,
    'credentials_oauth_expired': AgentCredentialsFailure.oauthExpired,
    'credentials_oauth_failed': AgentCredentialsFailure.oauthFailed,
    'credentials_applied_restart_failed': AgentCredentialsFailure.restartFailed,
    'credentials_unsupported_provider':
        AgentCredentialsFailure.unsupportedProvider,
    'credentials_unauthorized_device':
        AgentCredentialsFailure.unauthorizedDevice,
  };
  for (final value in vectors['failures']['positive'] as List) {
    final code = value['code'] as String;
    test('shared failure $code reaches the client enum and safe log', () async {
      final expected = failureMap[code]!;
      send = (body, {requestId}) async =>
          throw AgentCredentialsException.remote(code);
      await expectLater(
        client.status(),
        throwsA(
          isA<AgentCredentialsException>().having(
            (error) => error.failure,
            'failure',
            expected,
          ),
        ),
      );
      expectFailureLog();
      expect(events.last.$2['reason'], LogValue.name(expected));
    });
  }
  for (final error in [
    TimeoutException('PRIVATE-TEXT'),
    const SocketException('PRIVATE-TEXT'),
    const WebSocketException('PRIVATE-TEXT'),
    const HttpException('PRIVATE-TEXT'),
    const FormatException('mailbox_unavailable'),
  ]) {
    test(
      '${error.runtimeType} without a reply keeps its actual outcome',
      () async {
        send = (body, {requestId}) async => throw error;
        await expectLater(
          client.status(),
          throwsA(
            isA<AgentCredentialsException>().having(
              (error) => error.failure,
              'failure',
              error is TimeoutException
                  ? AgentCredentialsFailure.timedOut
                  : AgentCredentialsFailure.unreachable,
            ),
          ),
        );
        expect(
          events.last.$1,
          error is TimeoutException
              ? LogEvents.apiAgentCredentialsTimedOut
              : LogEvents.apiAgentCredentialsDegraded,
        );
        expect(
          events.last.$2['errorCode']?.encoded,
          error is TimeoutException
              ? 'provider_timeout'
              : 'agent_credentials_unreachable',
        );
        expectFailureLog();
      },
    );
  }
  for (final code in [
    'credentials_python_unavailable',
    'credentials_runtime_unavailable',
    'credentials_runtime_invalid',
    'credentials_hermes_failed',
    'PRIVATE-KEY-CANARY credentials_python_unavailable',
  ]) {
    test(
      'connector code is allowlisted and the actual command is logged: $code',
      () async {
        send = (body, {requestId}) async =>
            throw AgentCredentialsException.remote(code);
        await expectLater(
          client.status(),
          throwsA(isA<AgentCredentialsException>()),
        );
        expectFailureLog();
        final expected = code.startsWith('PRIVATE')
            ? 'agent_credentials_remote_unclassified'
            : code;
        expect(events.last.$2['connectorCode']?.encoded, expected);
        expect(events.last.$2['command']?.encoded, 'status');
        expect(
          jsonEncode(events.map((e) => e.$2).toList()),
          isNot(contains('PRIVATE-KEY-CANARY')),
        );
      },
    );
  }

  test('a failed capability probe names providers during key reuse', () async {
    send = (body, {requestId}) async => throw AgentCredentialsException.remote(
      'credentials_python_unavailable',
    );
    await expectLater(
      client.useExistingOpenRouterKey(
        consent: true,
        requestId: newAgentCredentialsRequestId(),
      ),
      throwsA(isA<AgentCredentialsException>()),
    );
    expectFailureLog();
    expect(events.last.$2['command']?.encoded, 'providers');
    expect(
      events.last.$2['connectorCode']?.encoded,
      'credentials_python_unavailable',
    );
    expect(sent.single, {'command': 'providers'});
  });

  test(
    'a reply applied inside its request logs the command and fixed code',
    () async {
      send = (body, {requestId}) async {
        await Future<void>.delayed(Duration.zero);
        recordAgentCredentialsReply(
          {'code': 'credentials_python_unavailable'},
          remoteError: true,
          diagnostic: (event, {required fields}) => events.add((event, fields)),
        );
        throw AgentCredentialsException.remote(
          'credentials_python_unavailable',
        );
      };
      await expectLater(
        client.status(),
        throwsA(isA<AgentCredentialsException>()),
      );
      final failures = events
          .where((e) => e.$1 == LogEvents.apiAgentCredentialsFailed)
          .toList();
      expect(failures, hasLength(2));
      for (final event in failures) {
        expect(event.$2['command']?.encoded, 'status');
        expect(
          event.$2['connectorCode']?.encoded,
          'credentials_python_unavailable',
        );
      }
    },
  );

  test(
    'uncorrelated failures preserve the fixed code and never invent a command',
    () {
      recordAgentCredentialsReply(
        {'code': 'credentials_python_unavailable'},
        remoteError: true,
        diagnostic: (event, {required fields}) => events.add((event, fields)),
      );
      expectFailureLog();
      expect(
        events.last.$2['connectorCode']?.encoded,
        'credentials_python_unavailable',
      );
      expect(events.last.$2['command']?.encoded, 'unknown');
      recordAgentCredentialsReply(
        {'code': 'PRIVATE-KEY-CANARY', 'command': 'PRIVATE-COMMAND-CANARY'},
        remoteError: true,
        diagnostic: (event, {required fields}) => events.add((event, fields)),
      );
      expect(
        events.last.$2['connectorCode']?.encoded,
        'agent_credentials_remote_unclassified',
      );
      expect(events.last.$2['command']?.encoded, 'unknown');
      expect(
        jsonEncode(events.map((e) => e.$2).toList()),
        isNot(contains('PRIVATE-KEY-CANARY')),
      );
    },
  );

  test('saved provider auth is typed in a status reply', () async {
    send = (body, {requestId}) async => Map<String, dynamic>.from(
      (vectors['results']['positive'] as List).first as Map,
    );
    final status = await client.status();
    expect(status.providers.map((p) => p.auth), [
      AgentCredentialAuth.apiKey,
      AgentCredentialAuth.oauth,
    ]);
    expect(events.last.$1, LogEvents.apiAgentCredentialsOk);
  });
}

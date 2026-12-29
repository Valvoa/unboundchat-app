// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/file_provisioning_store.dart';
import 'package:unboundchat/services/byoc/hetzner_cloud_client.dart';
import 'package:unboundchat/services/byoc/provisioning_orchestrator.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'provider_fixtures.dart';

const operationId = '0123456789abcdef';
ProvisioningPlan plan() => ProvisioningPlan(
  operationId: operationId,
  provider: ByocProvider.hetzner,
  location: 'fsn1',
  serverType: 'cx23',
  image: 'ubuntu-24.04',
);

final class _Reachability implements ConnectorReachability {
  int calls = 0;
  Future<void> Function()? action;
  @override
  Future<void> waitForConnector(ProvisioningPlan plan, String serverId) async {
    calls++;
    expect(serverId, '42');
    await action?.call();
  }
}

final class _CrashOnReceipt implements ProvisioningStore {
  _CrashOnReceipt(this.inner, [this.phase = ProvisioningPhase.waitingBoot]);
  final ProvisioningStore inner;
  final ProvisioningPhase phase;
  @override
  Future<T> exclusive<T>(Future<T> Function() action) =>
      inner.exclusive(action);
  @override
  Future<ProvisioningState?> read() => inner.read();
  @override
  Future<void> save(ProvisioningState state) {
    if (state.phase == phase) throw StateError('simulated crash');
    return inner.save(state);
  }
}

final class _Cloud {
  _Cloud(this.file) {
    adapter = FixtureAdapter((request) {
      final path = request.uri.path;
      if (request.method == 'POST' && path == '/v1/firewalls') {
        firewallCreates++;
        if (soldOutFirewall) return _soldOut();
        if (rejectFirewall) {
          return reply({
            'error': {'code': 'invalid_input'},
          }, status: 400);
        }
        return reply({
          'firewall': {'id': 7},
        });
      }
      if (path == '/v1/firewalls' && request.method == 'GET') {
        return reply({
          'firewalls': [
            {'id': 7, 'name': 'unbound-$operationId', 'rules': []},
          ],
        });
      }
      if (path == '/v1/servers' && request.method == 'POST') {
        serverCreates++;
        if (soldOutServer) return _soldOut();
        if (rejectServer) {
          return reply({
            'error': {'code': 'invalid_input'},
          }, status: 400);
        }
        if (rejectCreate) {
          return reply({
            'error': {'code': 'resource_limit_exceeded'},
          }, status: 403);
        }
        serverExists = true;
        if (loseReply) {
          throw DioException(
            requestOptions: request,
            type: DioExceptionType.receiveTimeout,
          );
        }
        return reply({
          'server': {'id': 42, 'status': 'initializing'},
          'action': {'id': 99},
        });
      }
      if (path == '/v1/servers' && request.method == 'GET') {
        return reply({
          'servers': [
            if (serverExists && visible)
              {'id': 42, 'status': 'running', 'name': 'unbound-$operationId'},
          ],
        });
      }
      if (path == '/v1/actions/99') {
        return reply({
          'action': {'id': 99, 'status': 'success'},
        });
      }
      if (path == '/v1/servers/42' && request.method == 'DELETE') {
        deletes++;
        if (!holdDelete) serverExists = false;
        return reply({});
      }
      if (path == '/v1/servers/42') {
        return serverExists
            ? reply({
                'server': {'id': 42, 'status': 'running'},
              })
            : reply({}, status: 404);
      }
      if (path == '/v1/firewalls/7' && request.method == 'DELETE') {
        firewallDeletes++;
        return reply({});
      }
      if (path == '/v1/firewalls/7' && request.method == 'GET') {
        return reply({}, status: 404);
      }
      throw StateError('unexpected request');
    });
    client = HetznerCloudClient(adapter: adapter, pollAttempts: 1);
  }
  final File file;
  late final FixtureAdapter adapter;
  late final HetznerCloudClient client;
  final reachability = _Reachability();
  bool serverExists = false;
  bool loseReply = false;
  bool visible = true;
  bool rejectCreate = false;
  bool rejectFirewall = false;
  bool rejectServer = false;
  bool soldOutFirewall = false;
  bool soldOutServer = false;
  bool holdDelete = false;
  int firewallCreates = 0;
  int serverCreates = 0;
  int deletes = 0;
  int firewallDeletes = 0;
  ProvisioningOrchestrator runner({
    ProvisioningStore? store,
    Duration? deadline,
  }) => ProvisioningOrchestrator(
    client: client,
    store: store ?? FileProvisioningStore(file),
    reachability: reachability,
    connectorDeadline: deadline ?? const Duration(seconds: 1),
  );
  Future<ProvisioningState?> read() {
    final store = FileProvisioningStore(file);
    return store.exclusive(store.read);
  }
}

/// A provider refusal with a definite code under a status outside the list.
ResponseBody _soldOut() => reply({
  'error': {'code': 'resource_unavailable'},
}, status: 412);

Future<_Cloud> _cloud() async {
  final dir = await Directory('build').createTemp('p9-journal-');
  addTearDown(() => dir.delete(recursive: true));
  final fixture = _Cloud(File('${dir.path}/journal.json'));
  addTearDown(fixture.client.close);
  return fixture;
}

Matcher byocFailure(ByocFailure failure) => isA<ByocException>().having(
  (error) => error.failure,
  'stable failure',
  failure,
);

void main() {
  test('lost create reply is reconciled without another POST', () async {
    final fixture = await _cloud();
    fixture.loseReply = true;
    final runner = fixture.runner();
    await runner.plan(plan());
    await expectLater(
      runner.resume(token: 'token_canary', userData: '#cloud-config'),
      throwsA(byocFailure(ByocFailure.unknown)),
    );
    expect((await fixture.read())!.phase, ProvisioningPhase.creatingServer);
    expect(
      (await fixture.runner().resume(token: 'token_canary')).phase,
      ProvisioningPhase.done,
    );
    expect(fixture.serverCreates, 1);
  });

  test(
    'unknown create with no visible receipt never retries or forgets intent',
    () async {
      final fixture = await _cloud();
      fixture.loseReply = true;
      fixture.visible = false;
      final runner = fixture.runner();
      await runner.plan(plan());
      for (var attempt = 0; attempt < 3; attempt++) {
        await expectLater(
          runner.resume(token: 'token_canary', userData: '#cloud-config'),
          throwsA(byocFailure(ByocFailure.unknown)),
        );
      }
      await expectLater(
        runner.cancel(token: 'token_canary', confirmed: true),
        throwsA(byocFailure(ByocFailure.unknown)),
      );
      expect((await fixture.read())!.phase, ProvisioningPhase.creatingServer);
      expect(fixture.serverCreates, 1);
      expect(fixture.deletes, 0);
    },
  );

  test(
    'known provider rejection permits an explicit corrected retry',
    () async {
      final fixture = await _cloud();
      fixture.rejectCreate = true;
      final runner = fixture.runner();
      await runner.plan(plan());
      await expectLater(
        runner.resume(token: 'token_canary', userData: '#cloud-config'),
        throwsA(byocFailure(ByocFailure.insufficientQuota)),
      );
      expect((await fixture.read())!.phase, ProvisioningPhase.firewallReady);
      fixture.rejectCreate = false;
      expect(
        (await runner.resume(
          token: 'token_canary',
          userData: '#cloud-config',
        )).phase,
        ProvisioningPhase.done,
      );
      expect(fixture.firewallCreates, 1);
    },
  );

  for (final firewall in [true, false]) {
    test(
      'HTTP 412 sold-out ${firewall ? 'firewall' : 'server'} create rolls back '
      'for a retry',
      () async {
        final fixture = await _cloud();
        fixture.soldOutFirewall = firewall;
        fixture.soldOutServer = !firewall;
        final runner = fixture.runner();
        await runner.plan(plan());
        await expectLater(
          runner.resume(token: 'token_canary', userData: '#cloud-config'),
          throwsA(byocFailure(ByocFailure.locationUnavailable)),
        );
        expect(
          (await fixture.read())!.phase,
          firewall
              ? ProvisioningPhase.planned
              : ProvisioningPhase.firewallReady,
        );
        fixture.soldOutFirewall = false;
        fixture.soldOutServer = false;
        expect(
          (await runner.resume(
            token: 'token_canary',
            userData: '#cloud-config',
          )).phase,
          ProvisioningPhase.done,
        );
        expect(fixture.firewallCreates, firewall ? 2 : 1);
        expect(fixture.serverCreates, firewall ? 1 : 2);
      },
    );
  }

  for (final firewall in [true, false]) {
    for (final cancel in [true, false]) {
      test(
        'HTTP 400 ${firewall ? 'firewall' : 'server'} rejection permits '
        '${cancel ? 'cancellation' : 'corrected retry'} after restart',
        () async {
          final fixture = await _cloud();
          fixture.rejectFirewall = firewall;
          fixture.rejectServer = !firewall;
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final runner = fixture.runner();
          await runner.plan(plan());
          await expectLater(
            runner.resume(token: 'token_canary', userData: '#cloud-config'),
            throwsA(
              isA<ByocException>().having((e) => e.httpStatus, 'status', 400),
            ),
          );
          final operation = firewall
              ? 'byoc_firewall_create'
              : 'byoc_server_create';
          expect(
            logs,
            contains(
              allOf(
                contains('event=api.provider.failed'),
                contains('operation=$operation'),
                contains('httpStatus=400'),
                contains('errorCode=provider_invalid_request'),
                contains('errorRuntimeType=ApplicationError'),
              ),
            ),
          );
          expect(
            (await fixture.read())!.phase,
            firewall
                ? ProvisioningPhase.planned
                : ProvisioningPhase.firewallReady,
          );
          fixture.rejectFirewall = false;
          fixture.rejectServer = false;
          final restarted = fixture.runner();
          if (cancel) {
            expect(
              (await restarted.cancel(
                token: 'token_canary',
                confirmed: true,
              )).phase,
              ProvisioningPhase.cancelled,
            );
            expect(fixture.deletes, 0);
            expect(fixture.firewallDeletes, firewall ? 0 : 1);
          } else {
            expect(
              (await restarted.resume(
                token: 'token_canary',
                userData: '#cloud-config',
              )).phase,
              ProvisioningPhase.done,
            );
          }
          expect(fixture.firewallCreates, firewall && !cancel ? 2 : 1);
          expect(
            fixture.serverCreates,
            firewall ? (cancel ? 0 : 1) : (cancel ? 1 : 2),
          );
        },
      );
    }
  }

  test('crash after firewall creation recovers that same firewall', () async {
    final fixture = await _cloud();
    final first = fixture.runner(
      store: _CrashOnReceipt(
        FileProvisioningStore(fixture.file),
        ProvisioningPhase.firewallReady,
      ),
    );
    await first.plan(plan());
    await expectLater(
      first.resume(token: 'token_canary', userData: '#cloud-config'),
      throwsStateError,
    );
    expect(
      (await fixture.runner().resume(
        token: 'token_canary',
        userData: '#cloud-config',
      )).phase,
      ProvisioningPhase.done,
    );
    expect(fixture.firewallCreates, 1);
    expect(fixture.serverCreates, 1);
  });

  test(
    'connector timeout stays unknown and resumes without creating resources',
    () async {
      final fixture = await _cloud();
      final pending = Completer<void>();
      fixture.reachability.action = () => pending.future;
      final runner = fixture.runner(deadline: const Duration(milliseconds: 20));
      await runner.plan(plan());
      await expectLater(
        runner.resume(token: 'token_canary', userData: '#cloud-config'),
        throwsA(
          isA<ByocException>().having((e) => e.timedOut, 'timeout', true),
        ),
      );
      expect((await fixture.read())!.phase, ProvisioningPhase.waitingConnector);
      pending.complete();
      fixture.reachability.action = null;
      expect(
        (await fixture.runner().resume(token: 'token_canary')).phase,
        ProvisioningPhase.done,
      );
      expect(fixture.serverCreates, 1);
    },
  );

  test(
    'rollback needs confirmation and waits for proven server deletion',
    () async {
      final fixture = await _cloud();
      final runner = fixture.runner();
      await runner.plan(plan());
      await runner.resume(token: 'token_canary', userData: '#cloud-config');
      await expectLater(
        runner.cancel(token: 'token_canary', confirmed: false),
        throwsA(byocFailure(ByocFailure.confirmationRequired)),
      );
      expect(fixture.deletes, 0);
      fixture.holdDelete = true;
      await expectLater(
        runner.cancel(token: 'token_canary', confirmed: true),
        throwsA(byocFailure(ByocFailure.unknown)),
      );
      expect((await fixture.read())!.phase, ProvisioningPhase.cancelling);
      expect(fixture.firewallDeletes, 0);
      fixture.holdDelete = false;
      expect(
        (await fixture.runner().cancel(
          token: 'token_canary',
          confirmed: true,
        )).phase,
        ProvisioningPhase.cancelled,
      );
      expect(fixture.firewallDeletes, 1);
      expect(
        (await runner.resume(
          token: 'token_canary',
          userData: '#cloud-config',
        )).phase,
        ProvisioningPhase.cancelled,
      );
      expect(fixture.serverCreates, 1);
    },
  );

  test('a concurrent caller cannot create a second paid server', () async {
    final fixture = await _cloud();
    final ready = Completer<void>();
    final release = Completer<void>();
    fixture.reachability.action = () {
      ready.complete();
      return release.future;
    };
    final first = fixture.runner();
    await first.plan(plan());
    final work = first.resume(token: 'token_canary', userData: '#cloud-config');
    await ready.future;
    await expectLater(
      fixture.runner().resume(token: 'token_canary', userData: '#cloud-config'),
      throwsA(byocFailure(ByocFailure.stateConflict)),
    );
    release.complete();
    await work;
    expect(fixture.serverCreates, 1);
  });

  test('a corrupt journal is refused, never treated as a new plan', () async {
    final fixture = await _cloud();
    await fixture.file.writeAsString('{"version":1,"phase":"done"}');
    await expectLater(
      fixture.runner().plan(plan()),
      throwsA(byocFailure(ByocFailure.stateConflict)),
    );
    expect(fixture.adapter.requests, isEmpty);
  });

  test(
    'an incomplete initial journal is refused before any paid operation',
    () async {
      final fixture = await _cloud();
      await File(
        '${fixture.file.path}.next',
      ).writeAsString('interrupted write');
      await expectLater(
        fixture.runner().plan(plan()),
        throwsA(byocFailure(ByocFailure.stateConflict)),
      );
      expect(fixture.adapter.requests, isEmpty);
    },
  );

  test(
    'crash after create resumes from disk without a second paid server',
    () async {
      final dir = await Directory('build').createTemp('p9-crash-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/journal.json');
      var creates = 0;
      final adapter = FixtureAdapter((request) {
        if (request.method == 'POST' && request.uri.path == '/v1/firewalls') {
          return reply({
            'firewall': {'id': 7},
          });
        }
        if (request.method == 'POST' && request.uri.path == '/v1/servers') {
          creates++;
          return reply({
            'server': {'id': 42, 'status': 'initializing'},
            'action': {'id': 99},
          });
        }
        if (request.uri.path == '/v1/servers') {
          return reply({
            'servers': [
              {'id': 42, 'status': 'running', 'name': 'unbound-$operationId'},
            ],
          });
        }
        if (request.uri.path == '/v1/servers/42') {
          return reply({
            'server': {'id': 42, 'status': 'running'},
          });
        }
        throw StateError('unexpected request');
      });
      final client = HetznerCloudClient(adapter: adapter);
      addTearDown(client.close);
      final first = ProvisioningOrchestrator(
        client: client,
        store: _CrashOnReceipt(FileProvisioningStore(file)),
        reachability: _Reachability(),
      );
      await first.plan(plan());
      await expectLater(
        first.resume(token: 'token_canary', userData: '#cloud-config'),
        throwsStateError,
      );
      final second = ProvisioningOrchestrator(
        client: client,
        store: FileProvisioningStore(file),
        reachability: _Reachability(),
      );
      expect(
        (await second.resume(token: 'token_canary')).phase,
        ProvisioningPhase.done,
      );
      expect(creates, 1);
      final persisted = await file.readAsString();
      expect(persisted, contains('"serverId":"42"'));
      expect(persisted, isNot(contains('token_canary')));
      expect(persisted, isNot(contains('#cloud-config')));
    },
  );
}

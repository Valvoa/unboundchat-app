// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/digital_ocean_client.dart';
import 'package:unboundchat/services/byoc/hetzner_cloud_client.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import 'provider_fixtures.dart';

const operation = '0123456789abcdef';
const name = 'unbound-$operation';
const tokenCanary = 'byoc_token_canary_42_private';
const dataCanary = 'byoc_pairing_canary_private';
const firewallUuid = 'bb4b2611-3d72-467b-8602-280330ecd65c';

Map<String, dynamic> doFirewall({
  String status = 'succeeded',
  List<Object> inbound = const [],
}) => {
  'id': firewallUuid,
  'name': name,
  'tags': [name],
  'inbound_rules': inbound,
  'status': status,
  'pending_changes': <Object>[],
};

CloudCreateRequest createRequest({
  String firewall = '7',
  String data = '#cloud-config',
}) => CloudCreateRequest(
  operationId: operation,
  location: 'fsn1',
  serverType: 'cx23',
  image: 'ubuntu-24.04',
  userData: data,
  firewallId: firewall,
);

Matcher failure(ByocFailure expected, {bool? timedOut}) => isA<ByocException>()
    .having((error) => error.failure, 'stable failure', expected)
    .having(
      (error) => timedOut == null || error.timedOut == timedOut,
      'timeout',
      true,
    );

void main() {
  test(
    'Hetzner create uses official body and attaches empty-rule firewall at birth',
    () async {
      // https://docs.hetzner.cloud/reference/cloud#servers-create-a-server
      // https://docs.hetzner.cloud/reference/cloud#firewalls-create-a-firewall
      final adapter = FixtureAdapter(
        (request) => reply(
          request.uri.path.endsWith('/firewalls')
              ? {
                  'firewall': {'id': 7},
                }
              : {
                  'server': {'id': 42, 'status': 'initializing'},
                  'action': {'id': 99},
                  'root_password': 'discarded_provider_credential',
                },
        ),
      );
      final client = HetznerCloudClient(adapter: adapter);
      addTearDown(client.close);
      final firewall = await client.createFirewall(tokenCanary, operation);
      final server = await client.createServer(
        tokenCanary,
        createRequest(firewall: firewall),
      );
      expect(adapter.requests[0].data, {
        'name': name,
        'labels': {'unbound-operation': operation},
        'rules': [],
      });
      expect(adapter.requests[1].data, {
        'name': name,
        'server_type': 'cx23',
        'image': 'ubuntu-24.04',
        'location': 'fsn1',
        'user_data': '#cloud-config',
        'ssh_keys': [],
        'labels': {'unbound-operation': operation},
        'firewalls': [
          {'firewall': 7},
        ],
        'start_after_create': true,
        'automount': false,
        'public_net': {'enable_ipv4': true, 'enable_ipv6': false},
      });
      expect(server.id, '42');
      expect(server.actionId, '99');
      for (final request in adapter.requests) {
        expect(request.uri.host, 'api.hetzner.cloud');
        expect(request.headers['Authorization'], 'Bearer $tokenCanary');
        expect(request.followRedirects, isFalse);
      }
    },
  );

  test('DO firewall is selected by tag before a droplet is created', () async {
    // https://docs.digitalocean.com/products/droplets/reference/api/droplets/
    // https://docs.digitalocean.com/products/networking/firewalls/reference/api/
    final adapter = FixtureAdapter((request) {
      if (request.uri.path == '/v2/tags') {
        return reply({
          'tag': {'name': name},
        });
      }
      if (request.uri.path.startsWith('/v2/firewalls')) {
        return reply({'firewall': doFirewall()});
      }
      return reply({
        'droplet': {'id': 42, 'status': 'new'},
        'links': {
          'actions': [
            {'id': 99, 'rel': 'create'},
          ],
        },
      });
    });
    final client = DigitalOceanClient(adapter: adapter);
    addTearDown(client.close);
    final firewall = await client.createFirewall(tokenCanary, operation);
    await client.createServer(
      tokenCanary,
      CloudCreateRequest(
        operationId: operation,
        location: 'nyc3',
        serverType: 's-1vcpu-1gb',
        image: 'ubuntu-24-04-x64',
        userData: '#cloud-config',
        firewallId: firewall,
      ),
    );
    expect(adapter.requests[0].data, {'name': name});
    expect(adapter.requests[1].data, {
      'name': name,
      'tags': [name],
      'inbound_rules': [],
      'outbound_rules': [
        {
          'protocol': 'tcp',
          'ports': 'all',
          'destinations': {
            'addresses': ['0.0.0.0/0', '::/0'],
          },
        },
        {
          'protocol': 'udp',
          'ports': 'all',
          'destinations': {
            'addresses': ['0.0.0.0/0', '::/0'],
          },
        },
        {
          'protocol': 'icmp',
          'destinations': {
            'addresses': ['0.0.0.0/0', '::/0'],
          },
        },
      ],
    });
    expect(adapter.requests[2].method, 'GET');
    expect(adapter.requests.last.data, {
      'name': name,
      'region': 'nyc3',
      'size': 's-1vcpu-1gb',
      'image': 'ubuntu-24-04-x64',
      'user_data': '#cloud-config',
      'ssh_keys': [],
      'tags': [name],
      'backups': false,
      'ipv6': false,
      'monitoring': false,
    });
    expect(
      adapter.requests.every((r) => r.uri.host == 'api.digitalocean.com'),
      isTrue,
    );
  });

  for (final provider in ByocProvider.values) {
    CloudProviderClient make(
      FixtureAdapter adapter, {
      Duration? deadline,
      int attempts = 2,
    }) => provider == ByocProvider.hetzner
        ? HetznerCloudClient(
            adapter: adapter,
            deadline: deadline ?? const Duration(seconds: 30),
            pollAttempts: attempts,
            sleep: (duration) async {},
          )
        : DigitalOceanClient(
            adapter: adapter,
            deadline: deadline ?? const Duration(seconds: 30),
            pollAttempts: attempts,
            sleep: (duration) async {},
          );

    for (final scenario in [
      (401, 'unauthorized', '', ByocFailure.invalidToken),
      (403, 'forbidden', '', ByocFailure.permissionMissing),
      (403, 'resource_limit_exceeded', '', ByocFailure.insufficientQuota),
      (
        422,
        'unprocessable_entity',
        'You have reached your Droplet limit',
        ByocFailure.insufficientQuota,
      ),
      (422, 'resource_unavailable', '', ByocFailure.locationUnavailable),
      (422, 'unprocessable_entity', 'unrecognised', ByocFailure.unknown),
      (429, 'rate_limit_exceeded', '', ByocFailure.rateLimited),
      (500, 'server_error', '', ByocFailure.unknown),
      (503, 'server_error', '', ByocFailure.unknown),
    ]) {
      test(
        '${provider.name} maps ${scenario.$1}/${scenario.$2} without provider prose',
        () async {
          final error = {
            'code': scenario.$2,
            'id': scenario.$2,
            'message': scenario.$3,
          };
          final client = make(
            FixtureAdapter(
              (r) => reply(
                provider == ByocProvider.hetzner ? {'error': error} : error,
                status: scenario.$1,
              ),
            ),
          );
          await expectLater(
            client.listLocations(tokenCanary),
            throwsA(failure(scenario.$4)),
          );
        },
      );
    }

    for (final type in [
      DioExceptionType.connectionTimeout,
      DioExceptionType.sendTimeout,
      DioExceptionType.receiveTimeout,
    ]) {
      test('${provider.name} treats $type as UNKNOWN', () async {
        final client = make(
          FixtureAdapter(
            (request) => throw DioException(
              requestOptions: request,
              type: type,
              message: tokenCanary,
            ),
          ),
        );
        await expectLater(
          client.listLocations(tokenCanary),
          throwsA(failure(ByocFailure.unknown, timedOut: true)),
        );
      });
    }

    test(
      '${provider.name} total deadline remains UNKNOWN and never retries',
      () async {
        final pending = Completer<ResponseBody>();
        final adapter = FixtureAdapter((request) => pending.future);
        final client = make(
          adapter,
          deadline: const Duration(milliseconds: 20),
        );
        await expectLater(
          client.listLocations(tokenCanary),
          throwsA(failure(ByocFailure.unknown, timedOut: true)),
        );
        pending.complete(reply({'unexpected': 'late success'}));
        expect(adapter.requests, hasLength(1));
      },
    );

    test(
      '${provider.name} does not call running server a success while action runs',
      () async {
        final adapter = FixtureAdapter(
          (request) => request.uri.path.contains('/actions/')
              ? reply({
                  'action': {'id': 99, 'status': 'running'},
                })
              : reply({
                  provider == ByocProvider.hetzner ? 'server' : 'droplet': {
                    'id': 42,
                    'status': provider == ByocProvider.hetzner
                        ? 'running'
                        : 'active',
                  },
                }),
        );
        final client = make(adapter);
        await expectLater(
          client.waitUntilRunning(
            tokenCanary,
            const CloudServer('42', CloudServerStatus.starting, actionId: '99'),
          ),
          throwsA(failure(ByocFailure.unknown, timedOut: true)),
        );
      },
    );

    test(
      '${provider.name} observes action completion and actual running status',
      () async {
        var polls = 0;
        final adapter = FixtureAdapter((request) {
          if (request.uri.path.contains('/actions/')) {
            polls++;
            return reply({
              'action': {
                'id': 99,
                'status': polls == 1
                    ? 'running'
                    : provider == ByocProvider.hetzner
                    ? 'success'
                    : 'completed',
              },
            });
          }
          return reply({
            provider == ByocProvider.hetzner ? 'server' : 'droplet': {
              'id': 42,
              'status': provider == ByocProvider.hetzner ? 'running' : 'active',
            },
          });
        });
        final server = await make(adapter).waitUntilRunning(
          tokenCanary,
          const CloudServer('42', CloudServerStatus.starting, actionId: '99'),
        );
        expect(server.status, CloudServerStatus.running);
        expect(polls, 2);
      },
    );

    test(
      '${provider.name} refuses oversized user data before network I/O',
      () async {
        final adapter = FixtureAdapter(
          (r) => throw StateError('must not send'),
        );
        final client = make(adapter);
        await expectLater(
          client.createServer(
            tokenCanary,
            createRequest(
              data: List.filled(client.userDataLimit + 1, 'a').join(),
            ),
          ),
          throwsFormatException,
        );
        expect(adapter.requests, isEmpty);
      },
    );

    test(
      '${provider.name} deletion remains unknown until absence is observed',
      () async {
        final adapter = FixtureAdapter(
          (request) => request.method == 'DELETE'
              ? reply({})
              : reply({
                  provider == ByocProvider.hetzner ? 'server' : 'droplet': {
                    'id': 42,
                    'status': 'off',
                  },
                }),
        );
        await expectLater(
          make(adapter).deleteServer(tokenCanary, '42'),
          throwsA(failure(ByocFailure.unknown, timedOut: true)),
        );
      },
    );

    test('${provider.name} absent server permits idempotent cleanup', () async {
      final client = make(FixtureAdapter((r) => reply({}, status: 404)));
      expect(await client.readServer(tokenCanary, '42'), isNull);
      await client.deleteServer(tokenCanary, '42');
    });

    test(
      '${provider.name} token and response canaries never enter logs',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final client = make(
          FixtureAdapter(
            (request) =>
                reply({'message': '$tokenCanary $dataCanary'}, status: 503),
          ),
        );
        try {
          await client.listLocations(tokenCanary);
          fail('expected a typed error');
        } on ByocException catch (error) {
          expect(error.toString(), 'provider_service_unavailable');
          // Check the exact error surface handed to normal caller diagnostics.
          AppLogger.instance.event(LogEvents.apiProviderFailed, error: error);
        }
        expect(lines, isNotEmpty);
        expect(lines.join(), isNot(contains(tokenCanary)));
        expect(lines.join(), isNot(contains(dataCanary)));
        expect(lines.join(), isNot(contains('Authorization')));
      },
    );
  }

  test(
    'DO never creates a droplet behind a pending or permissive firewall',
    () async {
      for (final firewall in [
        doFirewall(status: 'waiting'),
        doFirewall(
          inbound: [
            {'protocol': 'tcp', 'ports': '22'},
          ],
        ),
      ]) {
        final adapter = FixtureAdapter((r) => reply({'firewall': firewall}));
        final client = DigitalOceanClient(adapter: adapter);
        addTearDown(client.close);
        await expectLater(
          client.createServer(
            tokenCanary,
            createRequest(firewall: firewallUuid),
          ),
          throwsA(failure(ByocFailure.unknown)),
        );
        expect(adapter.requests.every((r) => r.method == 'GET'), isTrue);
      }
    },
  );

  test(
    'pagination never follows a provider URL with the bearer token',
    () async {
      final adapter = FixtureAdapter(
        (request) => reply({
          'regions': [
            {'slug': 'nyc3', 'name': 'New York 3', 'available': true},
          ],
          if (request.queryParameters['page'] == 1)
            'links': {
              'pages': {'next': 'https://untrusted.invalid/steal-token'},
            },
        }),
      );
      final client = DigitalOceanClient(adapter: adapter);
      addTearDown(client.close);
      expect(await client.listLocations(tokenCanary), hasLength(2));
      expect(adapter.requests.last.queryParameters['page'], 2);
      expect(
        adapter.requests.every((r) => r.uri.host == 'api.digitalocean.com'),
        isTrue,
      );
    },
  );

  test(
    'DO read rejection after firewall create keeps the write UNKNOWN',
    () async {
      final adapter = FixtureAdapter((request) {
        if (request.method == 'GET') {
          return reply({'id': 'forbidden'}, status: 403);
        }
        if (request.uri.path == '/v2/tags') {
          return reply({
            'tag': {'name': name},
          });
        }
        return reply({'firewall': doFirewall()});
      });
      final client = DigitalOceanClient(adapter: adapter);
      addTearDown(client.close);
      await expectLater(
        client.createFirewall(tokenCanary, operation),
        throwsA(
          isA<ByocException>()
              .having(
                (e) => e.failure,
                'unknown create effect',
                ByocFailure.unknown,
              )
              .having((e) => e.httpStatus, 'not safe to retry create', isNull),
        ),
      );
      expect(adapter.requests.where((r) => r.method == 'POST'), hasLength(2));
    },
  );

  test(
    'DO removes operation tags even when no firewall receipt was saved',
    () async {
      final adapter = FixtureAdapter((request) => reply({}, status: 404));
      final client = DigitalOceanClient(adapter: adapter);
      addTearDown(client.close);
      await client.deleteOperationMetadata(tokenCanary, operation);
      expect(adapter.requests.single.method, 'DELETE');
      expect(adapter.requests.single.uri.path, '/v2/tags/$name');
    },
  );

  test(
    'numeric image IDs use the integer arm of both API image unions',
    () async {
      // Both APIs accept an integer image ID or a string image name/slug.
      // https://docs.hetzner.cloud/reference/cloud#servers-create-a-server
      // https://docs.digitalocean.com/products/droplets/reference/api/droplets/
      for (final provider in ByocProvider.values) {
        final adapter = FixtureAdapter((request) {
          if (request.method == 'GET') {
            return reply({'firewall': doFirewall()});
          }
          return provider == ByocProvider.hetzner
              ? reply({
                  'server': {'id': 42, 'status': 'initializing'},
                  'action': {'id': 99},
                })
              : reply({
                  'droplet': {'id': 42, 'status': 'new'},
                  'links': {
                    'actions': [
                      {'id': 99},
                    ],
                  },
                });
        });
        final CloudProviderClient client = provider == ByocProvider.hetzner
            ? HetznerCloudClient(adapter: adapter)
            : DigitalOceanClient(adapter: adapter);
        await client.createServer(
          tokenCanary,
          CloudCreateRequest(
            operationId: operation,
            location: 'fsn1',
            serverType: 'cx23',
            image: '67794396',
            userData: '#cloud-config',
            firewallId: provider == ByocProvider.hetzner ? '7' : firewallUuid,
          ),
        );
        expect((adapter.requests.last.data as Map)['image'], 67794396);
      }
    },
  );
}

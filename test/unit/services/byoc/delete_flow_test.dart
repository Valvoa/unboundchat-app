// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/byoc/hetzner_cloud_client.dart';
import 'package:unboundchat/services/byoc/digital_ocean_client.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'provider_fixtures.dart';

void main() {
  deleteFailureTests();
  test(
    'delete waits for server action before retrying attached firewall',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var actionPolls = 0;
      var firewallDeletes = 0;
      final adapter = FixtureAdapter((request) {
        if (request.uri.path == '/v1/servers/42') {
          if (request.method == 'DELETE') {
            return reply({
              'action': {'id': 99, 'status': 'running'},
            });
          }
          return reply({}, status: 404);
        }
        if (request.uri.path == '/v1/actions/99') {
          actionPolls++;
          return reply({
            'action': {'status': actionPolls == 1 ? 'running' : 'success'},
          });
        }
        expect(actionPolls, 2, reason: 'server action must finish first');
        if (request.method == 'DELETE' && ++firewallDeletes == 1) {
          return reply({
            'error': {'code': 'resource_in_use'},
          }, status: 422);
        }
        return reply({}, status: request.method == 'GET' ? 404 : 200);
      });
      final cloud = HetznerCloudClient(
        adapter: adapter,
        pollAttempts: 3,
        sleep: (_) async {},
      );
      addTearDown(cloud.close);
      await cloud.deleteServer('fixture-token', '42');
      await cloud.deleteFirewall('fixture-token', '7');
      expect(firewallDeletes, 2);
      expect(
        logs.any(
          (l) =>
              l.contains('byoc_firewall_delete') &&
              l.contains('state=failed') &&
              l.contains('providerCode=resource_in_use'),
        ),
        isTrue,
      );
      expect(
        logs.any(
          (l) =>
              l.contains('byoc_firewall_delete_confirm') &&
              l.contains('state=ok') &&
              l.contains('httpStatusClass=4xx'),
        ),
        isTrue,
      );
      expect(adapter.requests.last.method, 'GET');
      expect(adapter.requests.last.uri.path, '/v1/firewalls/7');
    },
  );
}

void deleteFailureTests() {
  for (final provider in ByocProvider.values) {
    CloudProviderClient make(FixtureAdapter adapter) {
      if (provider == ByocProvider.hetzner) {
        final cloud = HetznerCloudClient(
          adapter: adapter,
          pollAttempts: 2,
          sleep: (_) async {},
        );
        addTearDown(cloud.close);
        return cloud;
      }
      final cloud = DigitalOceanClient(
        adapter: adapter,
        pollAttempts: 2,
        sleep: (_) async {},
      );
      addTearDown(cloud.close);
      return cloud;
    }

    final firewall = provider == ByocProvider.hetzner
        ? '7'
        : '12345678-1234-1234-1234-123456789abc';
    for (final confirmation in [false, true]) {
      test(
        '${provider.name} logs delete ${confirmation ? 'confirmation' : 'request'} permission denial',
        () async {
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final cloud = make(
            FixtureAdapter((request) {
              if (confirmation && request.method == 'DELETE') return reply({});
              final error = {
                'code': 'forbidden',
                'id': 'forbidden',
                'message': 'private-name 192.0.2.2 private-token',
              };
              return reply(
                provider == ByocProvider.hetzner ? {'error': error} : error,
                status: 403,
              );
            }),
          );
          await expectLater(
            cloud.deleteFirewall('private-token', firewall),
            throwsA(
              isA<ByocException>().having((e) => e.httpStatus, 'status', 403),
            ),
          );
          expect(
            logs.any(
              (l) =>
                  l.contains('state=failed') &&
                  l.contains('httpStatusClass=4xx') &&
                  l.contains('providerCode=forbidden') &&
                  l.contains('errorCode=byoc_permission_missing') &&
                  l.contains('reason=delete_permission_missing'),
            ),
            isTrue,
          );
          for (final secret in ['private-name', '192.0.2.2', 'private-token']) {
            expect(logs.join('\n'), isNot(contains(secret)));
          }
        },
      );
    }

    for (final malformed in [false, true]) {
      test(
        '${provider.name} does not finish while firewall is ${malformed ? 'unknown' : 'present'}',
        () async {
          final cloud = make(
            FixtureAdapter(
              (request) => reply(
                request.method == 'DELETE' || malformed
                    ? {}
                    : {
                        'firewall': {'id': firewall},
                      },
              ),
            ),
          );
          await expectLater(
            cloud.deleteFirewall('fixture-token', firewall),
            throwsA(
              isA<ByocException>().having(
                (e) => e.timedOut,
                'unknown vs deadline',
                !malformed,
              ),
            ),
          );
        },
      );
    }

    test(
      '${provider.name} waits for server absence before firewall and metadata',
      () async {
        var reads = 0;
        var firewallGone = false;
        final adapter = FixtureAdapter((request) {
          if (request.uri.path.contains(
            provider == ByocProvider.hetzner ? '/servers/' : '/droplets/',
          )) {
            if (request.method == 'DELETE') return reply({});
            if (++reads == 1) {
              return reply({
                provider == ByocProvider.hetzner ? 'server' : 'droplet': {
                  'id': 42,
                  'status': 'off',
                },
              });
            }
            return reply({}, status: 404);
          }
          expect(reads, 2);
          if (request.uri.path.contains('/firewalls/')) {
            if (request.method == 'GET') firewallGone = true;
            return reply({}, status: request.method == 'GET' ? 404 : 200);
          }
          expect(firewallGone, isTrue);
          return reply({});
        });
        final cloud = make(adapter);
        await cloud.deleteServer('fixture-token', '42');
        await cloud.deleteFirewall('fixture-token', firewall);
        await cloud.deleteOperationMetadata(
          'fixture-token',
          '0123456789abcdef',
        );
        expect(firewallGone, isTrue);
      },
    );
  }

  for (final code in ['resource_in_use', 'invalid_input']) {
    test(
      'Hetzner retries only resource_in_use, within the bound: $code',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final delays = <Duration>[];
        final adapter = FixtureAdapter(
          (_) => reply({
            'error': {'code': code},
          }, status: 422),
        );
        final cloud = HetznerCloudClient(
          adapter: adapter,
          pollAttempts: 3,
          pollInterval: const Duration(seconds: 1),
          sleep: (duration) async => delays.add(duration),
        );
        addTearDown(cloud.close);
        await expectLater(
          cloud.deleteFirewall('fixture-token', '7'),
          throwsA(isA<ByocException>()),
        );
        expect(adapter.requests.length, code == 'resource_in_use' ? 3 : 1);
        expect(
          delays,
          code == 'resource_in_use'
              ? [const Duration(seconds: 1), const Duration(seconds: 2)]
              : isEmpty,
        );
        expect(
          logs.any(
            (l) =>
                l.contains('state=failed') && l.contains('providerCode=$code'),
          ),
          isTrue,
        );
      },
    );
  }
}

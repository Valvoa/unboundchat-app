// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/digital_ocean_client.dart';
import 'package:unboundchat/services/byoc/hetzner_cloud_client.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'provider_fixtures.dart';

void main() {
  for (final provider in ByocProvider.values) {
    for (final refinement in {
      'resource_limit_exceeded': ByocFailure.insufficientQuota,
      'resource_unavailable': ByocFailure.locationUnavailable,
    }.entries) {
      test('F2 ${provider.name} refines HTTP 403 ${refinement.key}', () async {
        final adapter = FixtureAdapter((request) {
          final error = {'code': refinement.key, 'id': refinement.key};
          return reply(
            provider == ByocProvider.hetzner ? {'error': error} : error,
            status: 403,
          );
        });
        final CloudProviderClient client;
        if (provider == ByocProvider.hetzner) {
          final cloud = HetznerCloudClient(adapter: adapter);
          addTearDown(cloud.close);
          client = cloud;
        } else {
          final cloud = DigitalOceanClient(adapter: adapter);
          addTearDown(cloud.close);
          client = cloud;
        }
        await expectLater(
          client.deleteServer('private-token-canary', '42'),
          throwsA(
            isA<ByocException>()
                .having((e) => e.httpStatus, 'status', 403)
                .having((e) => e.failure, 'failure', refinement.value),
          ),
        );
      });
    }
    for (final status in [401, 403]) {
      for (final method in ['GET', 'DELETE']) {
        test(
          'F2 ${provider.name} $method distinguishes HTTP $status',
          () async {
            final lines = <String>[];
            AppLogger.instance.installSessionSink(lines.add);
            addTearDown(AppLogger.instance.clearSessionSink);
            final adapter = FixtureAdapter((request) {
              final error = {
                'code': status == 401 ? 'unauthorized' : 'forbidden',
                'id': status == 401 ? 'unauthorized' : 'forbidden',
                'message': 'private-response-canary',
              };
              return reply(
                provider == ByocProvider.hetzner ? {'error': error} : error,
                status: status,
              );
            });
            final CloudProviderClient client;
            if (provider == ByocProvider.hetzner) {
              final cloud = HetznerCloudClient(adapter: adapter);
              addTearDown(cloud.close);
              client = cloud;
            } else {
              final cloud = DigitalOceanClient(adapter: adapter);
              addTearDown(cloud.close);
              client = cloud;
            }
            final code = status == 401
                ? 'byoc_invalid_token'
                : 'byoc_permission_missing';
            await expectLater(
              method == 'DELETE'
                  ? client.deleteServer('private-token-canary', '42')
                  : client.readServer('private-token-canary', '42'),
              throwsA(
                isA<ByocException>()
                    .having((e) => e.httpStatus, 'status', status)
                    .having((e) => e.errorCode, 'code', code),
              ),
            );
            final reason = status == 401
                ? 'byoc_invalid_token'
                : method == 'DELETE'
                ? 'delete_permission_missing'
                : 'permission_missing';
            expect(
              lines.any(
                (l) =>
                    l.contains('errorCode=$code') &&
                    l.contains('reason=$reason'),
              ),
              isTrue,
            );
            expect(lines.join(), isNot(contains('private-response-canary')));
            expect(lines.join(), isNot(contains('private-token-canary')));
          },
        );
      }
    }
  }
}

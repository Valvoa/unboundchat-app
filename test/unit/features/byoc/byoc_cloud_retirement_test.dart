// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/digital_ocean_client.dart';
import 'package:unboundchat/services/byoc/hetzner_cloud_client.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'fixtures.dart';
import '../../services/byoc/provider_fixtures.dart';

void main() {
  for (final provider in ByocProvider.values) {
    for (final polling in [false, true]) {
      testWidgets('${provider.name} retirement cancels '
          '${polling ? 'polling sleep' : 'in-flight HTTP'}', (tester) async {
        final response = Completer<ResponseBody>();
        addTearDown(() {
          if (!response.isCompleted) response.complete(reply({}));
        });
        final adapter = FixtureAdapter(
          (_) => polling
              ? reply({
                  provider == ByocProvider.hetzner ? 'server' : 'droplet': {
                    'id': 42,
                    'status': 'off',
                  },
                })
              : response.future,
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final CloudProviderClient cloud;
        if (provider == ByocProvider.hetzner) {
          final client = HetznerCloudClient(
            adapter: adapter,
            pollInterval: const Duration(hours: 1),
          );
          cloud = client;
          addTearDown(client.close);
        } else {
          final client = DigitalOceanClient(
            adapter: adapter,
            pollInterval: const Duration(hours: 1),
          );
          cloud = client;
          addTearDown(client.close);
        }
        final controller = SetupFixture().controller();
        addTearDown(controller.dispose);
        controller.clients[CloudChoice.hetzner] = cloud;
        await controller.initialize();
        Object? failure;
        var completed = false;
        final request = polling
            ? cloud.waitUntilRunning(
                'private-token-canary',
                const CloudServer('42', CloudServerStatus.starting),
              )
            : cloud.listLocations('private-token-canary');
        unawaited(
          request.then<void>(
            (_) => completed = true,
            onError: (Object error) {
              failure = error;
              completed = true;
            },
          ),
        );
        await _pumpIo(tester);
        expect(adapter.requests, hasLength(1));
        expect(completed, isFalse);
        controller.retire();
        await _pumpIo(tester);
        expect(completed, isTrue);
        expect(failure, isA<ByocException>());
        expect(
          logs.any(
            (l) =>
                l.contains('operation=byoc_cloud') &&
                l.contains('errorCode=byoc_unknown') &&
                (l.contains('errorType=') || l.contains('causeType=')),
          ),
          isTrue,
        );
        if (!polling) {
          expect(adapter.requests.single.cancelToken?.isCancelled, isTrue);
        }
        expect(
          logs.any(
            (l) => l.contains('byoc_cloud_retire') && l.contains('cancelled'),
          ),
          isTrue,
        );
        await tester.pump(const Duration(hours: 2));
        expect(adapter.requests, hasLength(1));
        await expectLater(
          cloud.listLocations('private-token-canary'),
          throwsA(isA<ByocException>()),
        );
        expect(adapter.requests, hasLength(1));
        expect(logs.join(), isNot(contains('private-token-canary')));
      });
    }
  }
}

Future<void> _pumpIo(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 1));
  }
}

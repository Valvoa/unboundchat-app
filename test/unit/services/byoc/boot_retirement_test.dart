// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../features/byoc/fixtures.dart';
import 'provider_fixtures.dart';

class _Owner extends Mock implements ByocBootPairingOwner {}

void main() {
  test(
    'retirement state decode failure logs the exact step without content',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final owner = _Owner();
      when(
        () => owner.pending(),
      ).thenThrow(const FormatException('PRIVATE-CONTENT'));
      when(() => owner.retire()).thenAnswer((_) async {});
      final coordinator = BootPairingCoordinator.manual(
        mailbox: (_, _, _, _) async => {},
      );
      await coordinator.retireOwner(owner);
      final line = logs.singleWhere(
        (line) => line.contains('api.hermes_connect.degraded'),
      );
      expect(
        line,
        allOf(
          contains('stage=boot_cancel_state'),
          contains('gateway=none'),
          contains('errorRuntimeType=FormatException'),
          contains('errorCode=byoc_state_conflict'),
        ),
      );
      expect(line, isNot(contains('PRIVATE-CONTENT')));
    },
  );

  for (final paired in [false, true]) {
    test(
      'retirement keeps paired authority; unpaired still uses cancel ($paired)',
      () async {
        final owner = _Owner();
        final operations = <String>[];
        when(() => owner.pending()).thenAnswer(
          (_) async => {
            'state': paired ? 'paired' : 'prepared',
            'setup': {
              'url': 'wss://mailbox.example/e2e/v1',
              'binding': 'gw-test',
            },
          },
        );
        when(
          () => owner.retire(),
        ).thenAnswer((_) async => operations.add('retire'));
        when(
          () => owner.cancelProof(),
        ).thenAnswer((_) async => {'signature': 'proof'});
        final coordinator = BootPairingCoordinator.manual(
          mailbox: (url, binding, operation, proof) async {
            expect(url, 'wss://mailbox.example/e2e/v1');
            expect(binding, 'gw-test');
            expect(proof, {'signature': 'proof'});
            operations.add(operation);
            return {'type': 'cancelled'};
          },
        );
        await coordinator.retireOwner(owner);
        expect(operations, paired ? isEmpty : ['retire', 'cancel']);
      },
    );
  }

  for (final polling in [false, true]) {
    testWidgets('owner retirement cancels mailbox '
        '${polling ? 'polling sleep' : 'in-flight request'}', (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final response = Completer<ResponseBody>();
      addTearDown(() {
        if (!response.isCompleted) response.complete(reply({}));
      });
      final adapter = FixtureAdapter(
        (_) => polling ? reply({'candidates': []}) : response.future,
      );
      final box = ByocBootMailbox(
        () async => 'private-admission',
        adapter: adapter,
      );
      addTearDown(box.retire);
      final owner = _Owner();
      when(() => owner.pending()).thenAnswer(
        (_) async => {
          'state': 'prepared',
          'selected': true,
          'setup': {
            'url': 'wss://mailbox.example/e2e/v1',
            'binding': 'gw-test',
          },
        },
      );
      when(() => owner.pollProof()).thenAnswer((_) async => {});
      final coordinator = BootPairingCoordinator(
        ownerForPlan: (_) => owner,
        mailbox: box.request,
        onPaired: (_, _) async => fail('Retirement cannot finish pairing'),
        pollInterval: const Duration(hours: 1),
      );
      final container = ProviderContainer(
        overrides: [
          byocSetupBindingsProvider.overrideWithValue(
            ByocSetupBindings(
              store: MemoryProgress(),
              reachability: coordinator,
              bootstrap: (_, _) async => '#cloud-config',
              onRetire: box.retire,
            ),
          ),
          secureStorageProvider.overrideWithValue(SecureStorageService()),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(byocSetupControllerProvider);
      await controller.initialize();
      var completed = false;
      Object? failure;
      unawaited(
        coordinator
            .waitForConnector(
              ProvisioningPlan(
                operationId: '0123456789abcdef',
                provider: ByocProvider.hetzner,
                location: 'fsn1',
                serverType: 'cx23',
                image: 'ubuntu-24.04',
              ),
              '42',
            )
            .then<void>(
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
      await container.read(byocSetupRetirementProvider).quiesce();
      await _pumpIo(tester);
      expect(completed, isTrue);
      expect(failure, isA<ByocException>());
      expect(adapter.requests.single.cancelToken?.isCancelled, isTrue);
      await tester.pump(const Duration(hours: 2));
      expect(adapter.requests, hasLength(1));
      for (final operation in ['boot_wait', 'boot_mailbox_retire']) {
        expect(
          logs.any((l) => l.contains(operation) && l.contains('cancelled')),
          isTrue,
        );
      }
      await expectLater(
        box.request('wss://mailbox.example/e2e/v1', 'gw-test', 'poll', {}),
        throwsA(isA<ByocException>()),
      );
      expect(
        logs.any(
          (l) =>
              l.contains('boot_wait') &&
              l.contains('errorCode=') &&
              l.contains('causeType='),
        ),
        isTrue,
      );
      expect(logs.join(), isNot(contains('private-admission')));
      expect(logs.join(), isNot(contains('mailbox.example')));
    });
  }
}

Future<void> _pumpIo(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 1));
  }
}

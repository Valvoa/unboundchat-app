// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:unboundchat/services/background/hermes_background_send.dart';
import 'package:unboundchat/services/background/hermes_background_send_provider.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/local_data/startup_wait_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

class _Lifecycle extends Mock implements AppLifecycleService {}

class _TaskClient extends Fake implements ForegroundStreamingTaskClient {
  @override
  void setEngineTeardownHandler(Future<bool> Function() handler) {}
  @override
  Future<bool> get isRunning async => false;
  @override
  Future<void> setEngineOwner(bool active) async {}
}

Future<Object?> _wake() {
  const codec = StandardMethodCodec();
  final reply = Completer<Object?>();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        hermesBackgroundSendChannel.name,
        codec.encodeMethodCall(const MethodCall('drain')),
        (bytes) {
          try {
            reply.complete(bytes == null ? null : codec.decodeEnvelope(bytes));
          } on Object catch (error, stack) {
            reply.completeError(error, stack);
          }
        },
      );
  return reply.future;
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  test('native reservation retains the connected-network constraint', () {
    final source = File(
      'android/app/src/main/kotlin/com/marko/unboundchat/hermes/'
      'HermesBackgroundSendWorker.kt',
    ).readAsStringSync();
    expect(
      source,
      contains('OneTimeWorkRequestBuilder<HermesBackgroundSendWorker>()'),
    );
    expect(source, contains('.setRequiredNetworkType(NetworkType.CONNECTED)'));
    expect(source, contains('ExistingWorkPolicy.APPEND_OR_REPLACE'));
    expect(source, contains(').result.get()'));
  });

  for (final offline in [false, true]) {
    test(
      'headless startup drains ${offline ? 'offline queued' : 'online'} send '
      'once and foreground reopens ${offline ? 'after completion' : 'during execution'}',
      () async {
        final f = await runtimeTestFixture();
        await f.runtime.start(runtimeTestRoutes);
        final conversation = (await f.runtime.repository
            .findLatestE2eConversationId('gw-vector'))!;
        await f.runtime.close();
        final connected = Completer<void>();
        if (!offline) connected.complete();
        var scheduled = 0;
        binding.defaultBinaryMessenger.setMockMethodCallHandler(
          hermesBackgroundSendChannel,
          (call) async {
            expect(call.method, 'schedule');
            scheduled++;
            return null;
          },
        );
        final admission = HermesBackgroundSend(
          schedule: () =>
              hermesBackgroundSendChannel.invokeMethod<void>('schedule'),
        );
        final repository = DriftHermesMessengerRepository(
          f.db,
          reserveOutboxWake: admission.reserve,
        );
        await repository.queueText(
          conversationId: conversation,
          text: 'private-runtime-canary',
        );
        expect(scheduled, 1);
        expect(await f.db.select(f.db.hermesOutboxItems).get(), hasLength(1));
        expect(
          f.mailbox.requests.where((p) => p['operation'] == 'actions'),
          isEmpty,
        );
        binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
        final logs = <String>[];
        final logFile = File(
          'build/startfail-background-${offline ? 'offline' : 'online'}.log',
        );
        await logFile.writeAsString('');
        final logger = AppLogger.forTesting(logFile: logFile)
          ..installSessionSink(logs.add);
        AppLogger.instance.installSessionSink(logs.add);
        final runtime = HermesE2eRuntime(
          identity: f.db.localDataIdentity,
          repository: repository,
          requireCurrent: () {},
          connect:
              ({
                required url,
                required binding,
                required endpoint,
                required sign,
                required epoch,
                required routing,
                pairId,
                now,
              }) async => f.mailbox,
        );
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(f.db),
            hermesBackgroundSendPlatformProvider.overrideWithValue(
              TargetPlatform.android,
            ),
            hermesBackgroundSendLoggerProvider.overrideWithValue(logger),
            hermesE2eGatewaysProvider.overrideWith(
              (_) async => runtimeTestRoutes,
            ),
            hermesE2eRuntimeProvider.overrideWith((_) async {
              await runtime.start(runtimeTestRoutes);
              return runtime;
            }),
          ],
        );
        var permissions = 0;
        final service = BackgroundStreamingService(
          lifecycle: _Lifecycle(),
          foregroundTaskClient: _TaskClient(),
          isAndroid: true,
          notificationInitializer: () async {},
          notificationPermissionResolver: () async {
            permissions++;
            if (binding.lifecycleState != AppLifecycleState.resumed) {
              throw PlatformException(code: 'no_activity');
            }
            return true;
          },
        );
        final startup = StartupWaitController();
        var ready = false;
        // Model only the OS network constraint; startup, the database, crypto,
        // outbox executor and platform drain messages below are production code.
        final boot = connected.future
            .then(
              (_) => startup.wait('independent_services', service.initialize),
            )
            .then((_) {
              container.read(hermesBackgroundSendProvider);
              ready = true;
            });
        final actionEntered = Completer<void>();
        final actionReply = Completer<void>();
        f.mailbox.beforeActionsReply = (_) async {
          if (!actionEntered.isCompleted) actionEntered.complete();
          await actionReply.future;
        };
        addTearDown(() async {
          if (!connected.isCompleted) connected.complete();
          if (!actionReply.isCompleted) actionReply.complete();
          f.mailbox.beforeActionsReply = null;
          binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          startup.retry();
          await boot;
          await service.dispose();
          container.dispose();
          startup.dispose();
          await runtime.close();
          await repository.settleIconAssignments();
          await f.db.close();
          logger.clearSessionSink();
          AppLogger.instance.clearSessionSink();
          binding.defaultBinaryMessenger.setMockMethodCallHandler(
            hermesBackgroundSendChannel,
            null,
          );
        });
        if (offline) {
          await pumpEventQueue();
          expect(ready, isFalse);
          expect(permissions, 0);
          expect(await f.db.select(f.db.hermesOutboxItems).get(), hasLength(1));
          expect(
            f.mailbox.requests.where((p) => p['operation'] == 'actions'),
            isEmpty,
          );
          connected.complete();
        }
        await pumpEventQueue();
        expect(
          ready,
          isTrue,
          reason: 'headless startup must install drain without Retry',
        );
        expect(permissions, 0);
        expect(logs.join(), contains('state=deferred_until_resumed'));
        final drain = _wake();
        await actionEntered.future.timeout(const Duration(seconds: 10));
        // Online: reopen while the real encrypted action owns its attempt.
        // Offline: finish entirely headless before reopening, matching QA.
        if (!offline) {
          binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          await service.initialize();
          await pumpEventQueue();
          expect(permissions, 1);
        }
        final duplicate = _wake();
        expect(startup.state, StartupWaitState.waiting);
        actionReply.complete();
        expect(await drain, isTrue);
        expect(await duplicate, isTrue);
        expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
        if (offline) {
          expect(binding.lifecycleState, AppLifecycleState.detached);
          expect(permissions, 0);
          binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          await service.initialize();
          await pumpEventQueue();
          expect(permissions, 1);
        }
        expect(await _wake(), isTrue);
        expect(
          f.mailbox.requests.where(
            (p) =>
                p['operation'] == 'actions' && p['body']['type'] == 'send_text',
          ),
          hasLength(1),
        );
        expect(logs.join(), contains('sync.hermes_background_send.ok'));
        expect(logs.join(), isNot(contains('performance.startup_step.failed')));
        expect(logs.join(), isNot(contains('private-runtime-canary')));
      },
    );
  }
}

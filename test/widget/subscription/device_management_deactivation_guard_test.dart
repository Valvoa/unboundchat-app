// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/features/subscription/data/providers/device_management_provider.dart';
import 'package:unboundchat/features/subscription/presentation/screens/device_management_screen.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/subscription/device_management_service.dart'
    show DeviceManagementService;

import '../../helpers/test_app.dart';

class _MockDeviceManagementService extends Mock
    implements DeviceManagementService {}

void main() {
  late List<String> emittedLines;

  setUp(() async {
    await initTestPreferences();
    emittedLines = [];
    AppLogger.instance.installSessionSink(emittedLines.add);
  });

  tearDown(AppLogger.instance.clearSessionSink);

  testWidgets(
    'deactivation failure shows guidance, refreshes, and clears dialog busy',
    (tester) async {
      final service = _MockDeviceManagementService();
      final deactivation = Completer<void>();
      var deviceLoads = 0;
      when(
        () => service.deactivateDevice('remote-device'),
      ).thenAnswer((_) => deactivation.future);

      await tester.pumpWidget(
        _app(
          service,
          onLoadDevices: () {
            deviceLoads++;
            return [_remoteDevice];
          },
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(AppIcons.logout));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sign Out').last);
      await tester.pump();

      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      deactivation.completeError(
        StateError('remote write failed'),
        StackTrace.current,
      );
      await tester.pumpAndSettle();

      expect(
        find.text(
          "Couldn't confirm sign-out. "
          'Refresh the device list before trying again.',
        ),
        findsOneWidget,
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('Sign Out'), findsNWidgets(2));
      expect(deviceLoads, 2);
      expect(emittedLines, hasLength(1));
      expect(
        emittedLines.single,
        allOf(
          contains('event=subscription.device_deactivation.failed'),
          contains('timedOut=false'),
        ),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'deactivation timeout shows guidance, refreshes, and clears dialog busy',
    (tester) async {
      final service = _MockDeviceManagementService();
      final deactivation = Completer<void>();
      var deviceLoads = 0;
      when(
        () => service.deactivateDevice('remote-device'),
      ).thenAnswer((_) => deactivation.future);

      await tester.pumpWidget(
        _app(
          service,
          onLoadDevices: () {
            deviceLoads++;
            return [_remoteDevice];
          },
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(AppIcons.logout));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sign Out').last);
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      await tester.pump(
        InteractionBudgets.network + const Duration(milliseconds: 1),
      );
      await tester.pumpAndSettle();

      expect(
        find.text(
          "Couldn't confirm sign-out. "
          'Refresh the device list before trying again.',
        ),
        findsOneWidget,
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('Sign Out'), findsNWidgets(2));
      expect(deviceLoads, 2);
      expect(emittedLines, hasLength(1));
      expect(
        emittedLines.single,
        allOf(
          contains('WARNING'),
          contains('event=performance.bounded_operation.timed_out'),
          contains('boundedEvent=subscription_device_deactivation_failed'),
          contains('reason=deadline_exceeded'),
          contains('errorCode=operation_timed_out'),
          contains('timedOut=true'),
          contains('errorType=TimeoutException'),
        ),
      );
      expect(
        emittedLines.where(
          (line) =>
              line.contains('event=subscription.device_deactivation.failed'),
        ),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    },
    timeout: const Timeout(Duration(seconds: 10)),
  );
}

Widget _app(
  DeviceManagementService service, {
  required List<DeviceInfo> Function() onLoadDevices,
}) {
  return createTestApp(
    overrides: [
      deviceManagementServiceProvider.overrideWithValue(service),
      userDevicesProvider.overrideWith((ref) async => onLoadDevices()),
    ],
    child: const DeviceManagementScreen(),
  );
}

const _remoteDevice = DeviceInfo(
  id: 'row-1',
  deviceId: 'remote-device',
  deviceName: 'Office laptop',
  platform: 'windows',
);

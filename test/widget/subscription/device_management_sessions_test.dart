// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/subscription/data/providers/device_management_provider.dart';
import 'package:unboundchat/features/subscription/presentation/screens/device_management_screen.dart';
import 'package:unboundchat/services/subscription/device_management_service.dart'
    show DeviceManagementService;

import '../../helpers/test_app.dart';

class _Service extends Mock implements DeviceManagementService {}

const devices = [
  DeviceInfo(
    id: 'one',
    deviceId: 'phone',
    deviceName: 'Samsung S24 Ultra',
    platform: 'android',
    isCurrentDevice: true,
  ),
  DeviceInfo(
    id: 'two',
    deviceId: 'desktop',
    deviceName: 'Studio desktop',
    platform: 'windows',
  ),
];

void main() {
  late List<String> errorLogs;
  setUp(() {
    errorLogs = [];
    AppLogger.instance.installSessionSink(errorLogs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  setUp(initTestPreferences);
  testWidgets('device read failure writes a safe event', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          userDevicesProvider.overrideWithValue(
            AsyncError(StateError('private device names'), StackTrace.current),
          ),
        ],
        child: const DeviceManagementScreen(),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      errorLogs,
      contains(
        allOf(
          contains('event=subscription.devices_load.failed'),
          contains('errorType=StateError'),
          contains('errorCode=async_read_failed'),
        ),
      ),
    );
    expect(errorLogs.join(), isNot(contains('private device names')));
  });

  for (final locale in [const Locale('en'), const Locale('ar')]) {
    testWidgets('long device names and sign-out dialog fit at 2x: $locale', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        createTestApp(
          locale: locale,
          overrides: [
            userDevicesProvider.overrideWithValue(
              AsyncData([
                devices.first,
                for (var n = 0; n < 25; n++)
                  DeviceInfo(
                    id: 'remote-$n',
                    deviceId: 'remote-$n',
                    deviceName: 'Studio desktop with a long name $n',
                    platform: 'windows',
                  ),
              ]),
            ),
          ],
          child: const DeviceManagementScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final signOut = find.byIcon(AppIcons.logout).first;
      await tester.ensureVisible(signOut);
      await tester.pumpAndSettle();
      await tester.tap(signOut);
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(DeviceManagementScreen)),
      )!;
      expect(
        find.text(
          l10n.deactivateDeviceMessage('Studio desktop with a long name 0'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'shows own device, OS, and a named sign-out action only on others',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            userDevicesProvider.overrideWithValue(const AsyncData(devices)),
          ],
          child: const DeviceManagementScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Devices signed in: 2'), findsOneWidget);
      expect(
        find.text('Sign out any device you no longer use.'),
        findsOneWidget,
      );
      expect(find.text('SIGNED IN'), findsOneWidget);
      expect(find.text('This device'), findsOneWidget);
      expect(find.text('Android'), findsOneWidget);
      expect(find.text('Windows'), findsOneWidget);
      expect(find.byIcon(AppIcons.logout), findsOneWidget);
      expect(find.bySemanticsLabel('Sign Out: Studio desktop'), findsOneWidget);
      expect(
        find.bySemanticsLabel('Sign Out: Samsung S24 Ultra'),
        findsNothing,
      );
      Focus.of(tester.element(find.byIcon(AppIcons.logout))).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('Sign Out'), findsNWidgets(2));
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      semantics.dispose();
    },
  );

  testWidgets(
    'cancel sends no request; confirmed sign-out refreshes the list',
    (tester) async {
      final service = _Service();
      var currentDevices = devices;
      when(() => service.deactivateDevice('desktop')).thenAnswer((_) async {
        currentDevices = [devices.first];
      });
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            deviceManagementServiceProvider.overrideWithValue(service),
            userDevicesProvider.overrideWith((_) async => currentDevices),
          ],
          child: const DeviceManagementScreen(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(AppIcons.logout));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Its saved chats will stay on it.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      verifyNever(() => service.deactivateDevice(any()));
      await tester.tap(find.byIcon(AppIcons.logout));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sign Out').last);
      await tester.pumpAndSettle();
      verify(() => service.deactivateDevice('desktop')).called(1);
      expect(find.text('Studio desktop'), findsNothing);
      expect(find.text('Devices signed in: 1'), findsOneWidget);
    },
  );

  testWidgets(
    'failed registration still lists devices, explains disabled sign-out and can retry',
    (tester) async {
      final service = _Service();
      var failRegistration = true;
      when(() => service.registerDevice()).thenAnswer((_) async {
        if (failRegistration) throw StateError('registration unavailable');
      });
      when(() => service.getDevices()).thenAnswer((_) async => devices);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            supabaseReadyProvider.overrideWithValue(false),
            deviceManagementServiceProvider.overrideWithValue(service),
          ],
          child: const DeviceManagementScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Studio desktop'), findsOneWidget);
      expect(
        find.text(
          "Couldn't confirm this device. Remote sign-out is unavailable. Try again.",
        ),
        findsOneWidget,
      );
      expect(find.byIcon(AppIcons.logout), findsNothing);
      failRegistration = false;
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(find.byIcon(AppIcons.logout), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('every session counts against an unlimited device allowance', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          userDevicesProvider.overrideWithValue(
            AsyncData([
              for (var n = 0; n < 7; n++)
                DeviceInfo(id: '$n', deviceId: '$n', platform: 'android'),
            ]),
          ),
        ],
        child: const DeviceManagementScreen(),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Devices signed in: 7'), findsOneWidget);
    expect(find.text('Sign out any device you no longer use.'), findsOneWidget);
    expect(find.textContaining('of 5'), findsNothing);
    expect(find.textContaining('five devices'), findsNothing);
  });

  testWidgets(
    'offline load shows an error and retry, never an empty-device claim',
    (tester) async {
      var offline = true;
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            userDevicesProvider.overrideWith((_) async {
              if (offline) throw StateError('offline');
              return devices;
            }),
          ],
          child: const DeviceManagementScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Failed to load devices'), findsOneWidget);
      expect(find.text('No devices registered'), findsNothing);
      offline = false;
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(find.text('Studio desktop'), findsOneWidget);
    },
  );
}

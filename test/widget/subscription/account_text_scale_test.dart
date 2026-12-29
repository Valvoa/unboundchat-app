// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/features/subscription/data/providers/device_management_provider.dart';
import 'package:unboundchat/features/subscription/presentation/screens/device_management_screen.dart';
import 'package:unboundchat/features/tip_jar/data/tip_jar_repository.dart';
import 'package:unboundchat/features/tip_jar/data/tip_product.dart';
import 'package:unboundchat/features/tip_jar/presentation/providers/tip_jar_providers.dart';
import 'package:unboundchat/features/tip_jar/presentation/screens/tip_jar_sheet.dart';

import '../../helpers/test_app.dart';

class _TipRepository extends Mock implements TipJarRepository {}

const _tips = [
  TipProduct(
    tier: TipTier.small,
    storeProduct: BillingProduct('a', 'Coffee', 'Coffee', 1.99, '€1.99', 'EUR'),
  ),
  TipProduct(
    tier: TipTier.medium,
    storeProduct: BillingProduct('b', 'Lunch', 'Lunch', 4.99, '€4.99', 'EUR'),
  ),
  TipProduct(
    tier: TipTier.large,
    storeProduct: BillingProduct('c', 'Dinner', 'Dinner', 9.99, '€9.99', 'EUR'),
  ),
];

void main() {
  setUp(() async => initTestPreferences());

  testWidgets('tip cards fit at 2x text scale', (tester) async {
    tester.view.physicalSize = const Size(360, 780) * 3;
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          tipJarRepositoryProvider.overrideWithValue(_TipRepository()),
          tipProductsProvider.overrideWithValue(const AsyncData(_tips)),
        ],
        child: const MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(2)),
          child: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: SingleChildScrollView(child: TipJarSheet()),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('device rows fit at 2x text scale', (tester) async {
    tester.view.physicalSize = const Size(360, 780) * 3;
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          userDevicesProvider.overrideWithValue(
            const AsyncData([
              DeviceInfo(
                id: '1',
                deviceId: 'p',
                deviceName: 'Pixel 9 Pro',
                platform: 'android',
                isCurrentDevice: true,
              ),
              DeviceInfo(
                id: '2',
                deviceId: 's',
                deviceName: 'Studio desktop',
                platform: 'windows',
              ),
            ]),
          ),
        ],
        child: const MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(2)),
          child: DeviceManagementScreen(),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}

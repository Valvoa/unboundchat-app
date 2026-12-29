// SPDX-License-Identifier: MIT
import '../../support/e2e_controller_fixture.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_screen.dart';
import 'package:unboundchat/features/e2e/presentation/devices_screen.dart';
import '../../helpers/design_golden_harness.dart';
import 'add_code_golden_capture.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  testWidgets('r7 result names only verified metadata and preserves Done', (
    tester,
  ) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    var removes = 0;
    final semantics = tester.ensureSemantics();
    try {
      await pumpDesignGolden(
        tester,
        brightness: Brightness.light,
        formFactor: DesignGoldenFormFactor.mobile,
        locale: const Locale('en'),
        home: RepaintBoundary(
          key: const ValueKey('r7-owner'),
          child: Material(
            child: AddCodeScreen(
              screen: AddCodeFrame.a3,
              automatic: true,
              verifiedDeviceName: 'Study laptop',
              onDone: () {},
              onRemove: () => removes++,
            ),
          ),
        ),
      );
      expect(find.text('Study laptop added'), findsOneWidget);
      expect(find.text('Done'), findsOneWidget);
      expect(find.bySemanticsLabel('Remove device'), findsOneWidget);
      await tester.tap(find.text('Remove device'));
      expect(removes, 1);
      await tester.pumpAndSettle();
      await expectLater(
        find.byKey(const ValueKey('r7-owner')),
        matchesGoldenFile('goldens/add_auto_owner_result.png'),
      );
    } finally {
      semantics.dispose();
    }
  });
  testWidgets('r7 join progress has no comparison and reads Adding device', (
    tester,
  ) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      locale: const Locale('en'),
      home: const RepaintBoundary(
        key: ValueKey('r7-joining'),
        child: AddCodeScreen(screen: AddCodeFrame.b2, automatic: true),
      ),
    );
    expect(find.text('Adding device…'), findsOneWidget);
    await expectLater(
      find.byKey(const ValueKey('r7-joining')),
      matchesGoldenFile('goldens/add_auto_joiner_progress.png'),
    );
  });
  testWidgets('r7 used code changes only failure text', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    const boundary = ValueKey('r7-used-code');
    Future<void> render(bool used) => pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      locale: const Locale('en'),
      home: RepaintBoundary(
        key: boundary,
        child: AddCodeScreen(
          screen: AddCodeFrame.b4,
          automatic: true,
          codeAlreadyUsed: used,
          onNewCode: () {},
        ),
      ),
    );
    await render(false);
    await captureAddCodeGolden(
      tester,
      find.byKey(boundary),
      'before/add_auto_joiner_already_used',
    );
    await render(true);
    expect(
      find.text(
        'This code was already used. Make a new one on your other device.',
      ),
      findsOneWidget,
    );
    expect(find.text('Enter a new code'), findsOneWidget);
    await captureAddCodeGolden(
      tester,
      find.byKey(boundary),
      'add_auto_joiner_already_used',
    );
    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile('goldens/add_auto_joiner_already_used.png'),
    );
  });
  testWidgets('r7 devices row names the adding device', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    final controllerFixture =
        E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
          () => E2eDevicesController((ref) => _Devices()),
        );

    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: RepaintBoundary(
        key: const ValueKey('r7-devices'),
        child: E2eDevicesScreen(
          controllerProvider: controllerFixture.provider,
          now: () => DateTime(2026, 11, 5),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Added Nov 4 from Office desktop'),
      findsOneWidget,
    );
    await expectLater(
      find.byKey(const ValueKey('r7-devices')),
      matchesGoldenFile('goldens/add_auto_devices_added_from.png'),
    );
  });
}

final class _Devices implements E2eDeviceActions, E2eTrustedDeviceActions {
  @override
  Future<List<E2eDeviceRow>> load() async => [
    E2eDeviceRow(
      id: 'aa' * 16,
      fingerprint: 'bb' * 32,
      current: false,
      name: 'Study laptop',
      platform: 'linux',
      addedAt: DateTime(2026, 11, 4),
      addedBy: 'cc' * 16,
      addedFromDevice: 'Office desktop',
    ),
  ];
  @override
  Future<E2eDeviceChange> revoke(String endpoint) async =>
      E2eDeviceChange.applied;
  @override
  Future<E2eAddAuthority> authority() async => E2eAddAuthority.allowed;
  @override
  Stream<void> get authorityChanges => const Stream.empty();
  @override
  Future<bool> closeOffer() async => false;
  @override
  Future<bool> cancellationPending() async => false;
}

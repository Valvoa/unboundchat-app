// SPDX-License-Identifier: MIT
import '../../support/e2e_controller_fixture.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/e2e/data/add_code_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_devices_provider.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_page.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/features/e2e/presentation/devices_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_card.dart';

import '../../support/add_code_actions.dart';
import '../../unit/features/e2e/availability_fixture.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'device refresh preserves busy, authority and completion notifications',
    () async {
      final fixture =
          E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
            () => E2eDevicesController((_) => _Actions()),
          );
      final seen = <E2eDevicesState>[];
      fixture.listen((_, next) => seen.add(next));
      await fixture.notifier.refresh();
      expect(seen.map((state) => state.busy), [true, true, false]);
      expect(seen.map((state) => state.addAuthority), [
        E2eAddAuthority.checking,
        E2eAddAuthority.unavailable,
        E2eAddAuthority.unavailable,
      ]);
      await fixture.notifier.refreshAuthority();
      expect(seen, hasLength(4));
      expect(seen.first.devices, isEmpty);
      expect(seen.last.devices.first.id, 'first');
    },
  );

  const awakeChannel = MethodChannel('com.marko.unboundchat/screen_awake');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(
    () => messenger.setMockMethodCallHandler(awakeChannel, (_) async => null),
  );
  tearDown(() => messenger.setMockMethodCallHandler(awakeChannel, null));

  testWidgets(
    'cached availability enables Add on first re-entry frame; busy still disables',
    (tester) async {
      final f = AvailabilityFixture();
      final actions = _OwnerActions();
      final devices = E2eDevicesController(
        (ref) => actions,
        refreshAvailability: f.refresh,
      );
      addTearDown(f.dispose);

      // Keep the override's partition alive while the route itself disappears.
      final visible = ValueNotifier<bool>(true);
      addTearDown(visible.dispose);
      final root = UncontrolledProviderScope(
        container: f.container,
        child: ProviderScope(
          overrides: [
            e2eDevicesControllerProvider.overrideWith2((_) => devices),
          ],
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ValueListenableBuilder<bool>(
              valueListenable: visible,
              builder: (_, shown, _) => shown
                  ? const E2eDevicesPage(gatewayId: 'a')
                  : const SizedBox(),
            ),
          ),
        ),
      );
      await tester.pumpWidget(root);
      await tester.pumpAndSettle();
      CtaButton add() => tester.widget<CtaButton>(find.byType(CtaButton).first);
      expect(add().onPressed, isNotNull);
      visible.value = false;
      await tester.pump();
      await tester.pump();
      visible.value = true;
      await tester.pump();
      expect(add().onPressed, isNotNull);
      expect((f.discoveries, f.negotiations), (1, 1));
      f.pending = Completer<Set<String>>();
      f.changeGeneration();
      await tester.pump();
      expect(add().onPressed, isNull);
      f.pending!.complete({addCodeCapability});
      await tester.pumpAndSettle();
      expect(add().onPressed, isNotNull);
      final blocked = Completer<void>();
      actions.loadBarrier = blocked.future;
      final refreshing = devices.refresh();
      await tester.pump();
      expect(add().onPressed, isNull);
      blocked.complete();
      await refreshing;
      await tester.pumpAndSettle();
      expect(add().onPressed, isNotNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('non-owner sees devices and owner authority explanation', (
    tester,
  ) async {
    final actions = _OwnerActions()
      ..authorityValue = E2eAddAuthority.ownerRequired;
    final controllerFixture =
        E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
          () => E2eDevicesController((ref) => actions),
        );
    final controller = controllerFixture.notifier;

    await tester.pumpWidget(
      controllerFixture.scope(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: E2eDevicesScreen(
            controllerProvider: controllerFixture.provider,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text('Adding a device requires owner authority.'),
      findsOneWidget,
    );
    expect(find.text('Add another device'), findsNothing);
    expect(find.text('AAAA AAAA'), findsOneWidget);
    expect(find.text('BBBB BBBB'), findsOneWidget);
    expect(find.text('This device'), findsOneWidget);
    expect(find.text('Device BBBB BBBB'), findsOneWidget);
    expect(find.text('second'), findsNothing);
    expect(find.byIcon(Icons.link_off), findsNothing);
    expect(controller.canAdd, isFalse);
    expect(controller.canRevoke, isFalse);
  });
  testWidgets('Devices uses code only across unavailable and retry states', (
    tester,
  ) async {
    final devices = E2eDevicesController((ref) => _OwnerActions());
    final actions = TestAddCodeActions()
      ..view = const AddCodeView(AddCodePhase.showingCode);
    final code = AddCodeController((ref) => actions);

    var availability = Completer<bool>();
    final container = ProviderContainer(
      overrides: [
        e2eDevicesControllerProvider.overrideWith2((binding) => devices),
        addCodeAvailabilityProvider.overrideWith(
          (ref, binding) => availability.future,
        ),
        addCodeControllerProvider.overrideWith2((binding) => code),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: E2eDevicesPage(gatewayId: 'gw-owner'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final add = find.text('Add another device');
    expect(
      tester.getTopLeft(find.byType(SettingsCard)).dy -
          tester.getBottomLeft(add).dy,
      greaterThanOrEqualTo(16),
    );
    await tester.tap(add);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.qr_code), findsNothing);
    availability.complete(true);
    await tester.pumpAndSettle();
    await tester.tap(add);
    await tester.pumpAndSettle();
    expect(find.byType(AddCodePage), findsOneWidget);
    expect(actions.starts, 1);
    expect(find.text('Your code'), findsOneWidget);
    expect(find.byIcon(Icons.qr_code), findsNothing);
    expect(find.text('Waiting for your server to confirm'), findsNothing);
    // A subsequent unavailable discovery must never switch enrollment modes.
    availability = Completer<bool>()..complete(false);
    container.invalidate(addCodeAvailabilityProvider('gw-owner'));
    actions.view = const AddCodeView(AddCodePhase.unavailable);
    actions.onChanged();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(AddCodePage), findsNothing);
    expect(
      container.read(addCodeAvailabilityProvider('gw-owner')).asData?.value,
      isFalse,
    );
    await tester.tap(add);
    await tester.pumpAndSettle();
    expect(find.byType(AddCodePage), findsNothing);
    expect(find.byIcon(Icons.qr_code), findsNothing);
    expect(find.text('compare-only'), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets('cancel stays unknown until a receipt and logs failures', (
    tester,
  ) async {
    final events = <String>[];
    AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
      if (data?['state'] == 'cancel_unknown') {
        expect(data?['errorRuntimeType'], isNotNull);
        expect(data?['errorCode'], isNotNull);
        events.add(event);
      }
    });
    addTearDown(AppLogger.instance.clearBreadcrumbSink);
    final actions = _OwnerActions()
      ..pendingCancellation = true
      ..receipt = Completer<void>();
    final controllerFixture =
        E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
          () => E2eDevicesController((ref) => actions),
        );
    final controller = controllerFixture.notifier;

    await controller.refresh();
    expect(controller.cancelling, isTrue);
    final closing = controller.closeOffer();
    expect(controller.result, E2eDeviceChange.pending);
    expect(controller.offerCancelled, isFalse);
    actions.receipt!.completeError(TimeoutException('unconfirmed'));
    await closing;
    expect(controller.result, E2eDeviceChange.unknown);
    expect(controller.offerCancelled, isFalse);
    expect(controller.cancelling, isTrue);
    expect(events, hasLength(1));
    actions.receipt = null;
    actions.confirmed = false;
    await controller.closeOffer();
    expect(controller.offerCancelled, isFalse);
    expect(controller.result, E2eDeviceChange.unknown);
    expect(events, hasLength(2));
    actions.confirmed = true;
    await controller.closeOffer();
    expect(controller.offerCancelled, isTrue);
    expect(controller.cancelling, isFalse);
  });
  group('revoke asks first and names the tapped device', () {
    late _OwnerActions actions;
    late AppLocalizations l;

    Future<void> pumpDevices(
      WidgetTester tester,
      List<E2eDeviceRow> rows,
    ) async {
      actions = _OwnerActions()..rows = rows;
      final controllerFixture =
          E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
            () => E2eDevicesController((ref) => actions),
          );
      l = await AppLocalizations.delegate.load(const Locale('en'));
      await tester.pumpWidget(
        controllerFixture.scope(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: E2eDevicesScreen(
              controllerProvider: controllerFixture.provider,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Finder revokeOf(String id) => find.descendant(
      of: find.byKey(ValueKey(id)),
      matching: find.byIcon(Icons.link_off),
    );

    final twoDevices = [
      E2eDeviceRow(id: 'first', fingerprint: 'aa' * 32, current: true),
      E2eDeviceRow(
        id: 'second',
        fingerprint: 'bb' * 32,
        current: false,
        name: 'Pixel 7',
      ),
    ];

    testWidgets('the tap only opens the confirmation', (tester) async {
      await pumpDevices(tester, twoDevices);
      await tester.tap(revokeOf('second'));
      await tester.pumpAndSettle();
      expect(find.text('Remove Pixel 7?'), findsOneWidget);
      expect(find.text('This action cannot be undone.'), findsOneWidget);
      expect(find.text(l.cancel), findsOneWidget);
      expect(find.text('Remove device'), findsOneWidget);
      expect(actions.revoked, isEmpty);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('Cancel keeps the device', (tester) async {
      await pumpDevices(tester, twoDevices);
      await tester.tap(revokeOf('second'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l.cancel));
      await tester.pumpAndSettle();
      expect(find.text('Remove Pixel 7?'), findsNothing);
      expect(actions.revoked, isEmpty);
      expect(find.byKey(const ValueKey('first')), findsOneWidget);
      expect(find.byKey(const ValueKey('second')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a barrier tap keeps the device', (tester) async {
      await pumpDevices(tester, twoDevices);
      await tester.tap(revokeOf('second'));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(find.text('Remove Pixel 7?'), findsNothing);
      expect(actions.revoked, isEmpty);
      expect(find.byKey(const ValueKey('first')), findsOneWidget);
      expect(find.byKey(const ValueKey('second')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('Remove device revokes that row once', (tester) async {
      await pumpDevices(tester, twoDevices);
      await tester.tap(revokeOf('second'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove device'));
      await tester.pumpAndSettle();
      expect(actions.revoked, ['second']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a repeated name adds the short code', (tester) async {
      await pumpDevices(tester, [
        ...twoDevices,
        E2eDeviceRow(
          id: 'third',
          fingerprint: 'cc' * 32,
          current: false,
          name: 'Pixel 7',
        ),
      ]);
      await tester.tap(revokeOf('third'));
      await tester.pumpAndSettle();
      expect(find.text('Remove Pixel 7 · CCCC CCCC?'), findsOneWidget);
      await tester.tap(find.text('Remove device'));
      await tester.pumpAndSettle();
      expect(actions.revoked, ['third']);
      await tester.pumpWidget(const SizedBox());
    });
  });
  for (final dark in [false, true]) {
    for (final width in [360.0, 1280.0]) {
      testWidgets(
        'revoke keeps unconfirmed device; confirmed rotation removes it $dark $width',
        (tester) async {
          tester.view.physicalSize = Size(width, 1100);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final actions = _OwnerActions();
          final controllerFixture =
              E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
                () => E2eDevicesController((ref) => actions),
              );

          final semantics = tester.ensureSemantics();
          await tester.pumpWidget(
            controllerFixture.scope(
              MaterialApp(
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                theme: AppTheme.fromSeed(
                  dark ? Colors.cyan : Colors.amber,
                  dark ? Brightness.dark : Brightness.light,
                ),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: const TextScaler.linear(2),
                    disableAnimations: true,
                  ),
                  child: child!,
                ),
                home: E2eDevicesScreen(
                  controllerProvider: controllerFixture.provider,
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final l = await AppLocalizations.delegate.load(const Locale('en'));
          expect(find.text('AAAA AAAA'), findsOneWidget);
          expect(find.text('BBBB BBBB'), findsOneWidget);
          await tester.tap(find.byTooltip(l.aiSharingRevoke));
          await tester.pumpAndSettle();
          expect(actions.revoked, isEmpty);
          await tester.tap(find.text(l.addCodeRemoveDevice));
          await tester.pumpAndSettle();
          expect(actions.lastRevoked, 'second');
          expect(find.text('BBBB BBBB'), findsOneWidget);
          expect(find.text(l.e2ePairingUnknown), findsOneWidget);
          actions.confirm = true;
          await tester.tap(find.byTooltip(l.aiSharingRevoke));
          await tester.pumpAndSettle();
          await tester.tap(find.text(l.addCodeRemoveDevice));
          await tester.pumpAndSettle();
          expect(find.text('BBBB BBBB'), findsNothing);
          expect(find.text('AAAA AAAA'), findsOneWidget);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox());
          await tester.pump();
          semantics.dispose();
        },
      );
    }
  }
}

class _OwnerActions extends _Actions implements E2eTrustedDeviceActions {
  E2eAddAuthority authorityValue = E2eAddAuthority.allowed;
  bool pendingCancellation = false;
  @override
  Future<E2eAddAuthority> authority() async => authorityValue;
  @override
  Stream<void> get authorityChanges => const Stream.empty();

  bool confirmed = true;
  Completer<void>? receipt;
  @override
  Future<bool> cancellationPending() async => pendingCancellation;
  @override
  Future<bool> closeOffer() async {
    await receipt?.future;
    return confirmed;
  }
}

class _Actions implements E2eDeviceActions {
  Future<void>? loadBarrier;
  List<E2eDeviceRow>? rows;
  final revoked = <String>[];
  String? get lastRevoked => revoked.isEmpty ? null : revoked.last;
  bool confirm = false, removed = false;
  @override
  Future<List<E2eDeviceRow>> load() async {
    await loadBarrier;
    if (rows case final rows?) return rows;
    return [
      E2eDeviceRow(id: 'first', fingerprint: 'aa' * 32, current: true),
      if (!removed)
        E2eDeviceRow(id: 'second', fingerprint: 'bb' * 32, current: false),
    ];
  }

  @override
  Future<E2eDeviceChange> revoke(String endpoint) async {
    revoked.add(endpoint);
    if (!confirm) return E2eDeviceChange.unknown;
    removed = true;
    return E2eDeviceChange.applied;
  }
}

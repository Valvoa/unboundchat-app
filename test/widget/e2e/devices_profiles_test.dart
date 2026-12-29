// SPDX-License-Identifier: MIT
import '../../support/e2e_controller_fixture.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/features/e2e/presentation/devices_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_chip.dart';

void main() {
  setUp(() => PlatformUI.debugIsDesktopOverride = false);
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);
  final now = DateTime(2026, 11, 3, 12);
  for (final failure in [null, 'profiles', 'reload']) {
    final fails = failure != null;
    testWidgets(
      'offline profiles do not block rows or controls, failure=$failure',
      (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final actions = _DeferredProfiles(failReload: failure == 'reload');
        final controllerFixture =
            E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
              () => E2eDevicesController((ref) => actions),
            );
        final controller = controllerFixture.notifier;

        var adds = 0;
        await tester.pumpWidget(
          controllerFixture.scope(
            MaterialApp(
              theme: AppTheme.fromSeed(Colors.blue, Brightness.light),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: E2eDevicesScreen(
                controllerProvider: controllerFixture.provider,
                onAddCode: () => adds++,
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('Device BBBB BBBB'), findsOneWidget);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        expect(controller.canAdd, isTrue);
        expect(controller.canRevoke, isTrue);
        expect(
          tester
              .widget<IconButton>(
                find.widgetWithIcon(IconButton, Icons.refresh),
              )
              .onPressed,
          isNotNull,
        );
        expect(
          tester
              .widget<IconButton>(
                find.widgetWithIcon(IconButton, Icons.link_off),
              )
              .onPressed,
          isNotNull,
        );
        await tester.tap(find.text('Add another device'));
        expect(adds, 1);
        // Refresh remains usable but does not queue another stalled metadata read.
        await tester.tap(find.byIcon(Icons.refresh));
        await tester.pump();
        expect(actions.refreshes, 1);
        if (failure == 'profiles') {
          actions.profiles.completeError(StateError('PRIVATE PROFILE'));
        } else {
          actions.profiles.complete();
        }
        await tester.pumpAndSettle();
        expect(
          find.text(fails ? 'Device BBBB BBBB' : 'PRIVATE PEER'),
          findsOneWidget,
        );
        expect(controller.unavailable, isFalse);
        expect(controller.result, isNull);
        expect(controller.canAdd, isTrue);
        if (fails) {
          expect(logs.join(), contains('api.device_profiles.degraded'));
          expect(logs.join(), contains('errorRuntimeType='));
          expect(logs.join(), contains('errorCode='));
        }
        expect(logs.join(), isNot(contains('PRIVATE')));
      },
    );
  }
  test('late enrichment cannot restore a revoked membership row', () async {
    final actions = _RacingProfiles();
    final controllerFixture =
        E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
          () => E2eDevicesController((ref) => actions),
        );
    final controller = controllerFixture.notifier;

    await controller.refresh();
    actions.profiles.complete();
    await Future<void>.delayed(Duration.zero);
    expect(actions.blocked, isTrue);
    await controller.revoke('peer');
    expect(controller.result, E2eDeviceChange.applied);
    expect(controller.devices, isEmpty);
    actions.reload.complete();
    await Future<void>.delayed(Duration.zero);
    expect(controller.devices, isEmpty);
    expect(controller.result, E2eDeviceChange.applied);
  });
  testWidgets('presence expires at its boundary without a profile fetch', (
    tester,
  ) async {
    var clock = DateTime(2026, 11, 5, 12);
    final controllerFixture =
        E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
          () => E2eDevicesController(
            (ref) => _Rows([
              E2eDeviceRow(
                id: 'peer',
                fingerprint: 'ab' * 32,
                current: false,
                lastSeenAt: clock.subtract(const Duration(seconds: 119)),
              ),
            ]),
          ),
        );

    await tester.pumpWidget(
      controllerFixture.scope(
        MaterialApp(
          theme: AppTheme.fromSeed(Colors.blue, Brightness.light),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: E2eDevicesScreen(
            controllerProvider: controllerFixture.provider,
            now: () => clock,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('● Online'), findsOneWidget);
    clock = clock.add(const Duration(seconds: 1, milliseconds: 1));
    await tester.pump(const Duration(seconds: 1, milliseconds: 1));
    expect(find.text('● Online'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'mounted Devices enriches membership, refreshes and expires without fetching',
    (tester) async {
      var clock = DateTime(2026, 11, 5, 12);
      final actions = _LiveProfiles(() => clock);
      final controllerFixture =
          E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
            () => E2eDevicesController((ref) => actions),
          );
      final controller = controllerFixture.notifier;

      addTearDown(() => unawaited(actions.membership.close()));
      await tester.pumpWidget(
        controllerFixture.scope(
          MaterialApp(
            theme: AppTheme.fromSeed(Colors.blue, Brightness.light),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: E2eDevicesScreen(
              controllerProvider: controllerFixture.provider,
              now: () => clock,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      actions.peer = true;
      actions.membership.add(null);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('peer')), findsOneWidget);
      expect(find.text('● Online'), findsNothing);
      actions.seen = clock;
      clock = clock.add(const Duration(seconds: 30));
      await tester.pump(const Duration(seconds: 30));
      await tester.pumpAndSettle();
      expect(find.text('● Online'), findsOneWidget);
      expect(actions.reads, greaterThanOrEqualTo(3));
      final beforeRotation = actions.reads;
      actions.revision++;
      actions.membership.add(null);
      await tester.pumpAndSettle();
      expect(
        actions.reads,
        beforeRotation + 1,
        reason: 'A signed rotation refreshes presence even with the same IDs',
      );
      // Cross the boundary before the next 30-second refresh is due. Timers
      // rebuild presence from the observation, without making another request.
      clock = actions.seen!.add(const Duration(minutes: 2, milliseconds: 1));
      final reads = actions.reads;
      await tester.pump(const Duration(seconds: 90, milliseconds: 1));
      await tester.pump();
      expect(find.text('● Online'), findsNothing);
      // Repeating refreshes also ran during this long pump; separately prove an
      // exact expiry with metadata reads held pending.
      actions.pending = Completer<void>();
      actions.seen = clock.subtract(const Duration(seconds: 119));
      await controller.refreshAuthority();
      await tester.pump();
      expect(find.text('● Online'), findsOneWidget);
      final beforeExpiry = actions.reads;
      clock = clock.add(const Duration(seconds: 1, milliseconds: 1));
      await tester.pump(const Duration(seconds: 1, milliseconds: 1));
      expect(find.text('● Online'), findsNothing);
      expect(actions.reads, beforeExpiry);
      expect(actions.reads, greaterThanOrEqualTo(reads));
      actions.pending!.complete();
      await tester.pumpWidget(const SizedBox());
    },
  );

  Future<void> pump(
    WidgetTester tester,
    List<E2eDeviceRow> rows, {
    Locale locale = const Locale('en'),
    double scale = 1,
  }) async {
    final controllerFixture =
        E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
          () => E2eDevicesController((ref) => _Rows(rows)),
        );

    await tester.pumpWidget(
      controllerFixture.scope(
        MaterialApp(
          theme: AppTheme.fromSeed(Colors.blue, Brightness.light),
          locale: locale,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: E2eDevicesScreen(
            controllerProvider: controllerFixture.provider,
            now: () => now,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'online includes the two minute boundary; older activity is relative',
    (tester) async {
      await pump(tester, [
        E2eDeviceRow(
          id: 'a',
          fingerprint: 'aa' * 32,
          current: false,
          lastSeenAt: now.subtract(const Duration(minutes: 2)),
        ),
        E2eDeviceRow(
          id: 'b',
          fingerprint: 'bb' * 32,
          current: false,
          lastSeenAt: now.subtract(const Duration(minutes: 2, milliseconds: 1)),
        ),
        E2eDeviceRow(id: 'c', fingerprint: 'cc' * 32, current: false),
      ]);
      expect(find.text('● Online'), findsOneWidget);
      expect(find.text('Last online 11:57'), findsOneWidget);
      expect(
        tester.widget<ListTile>(find.byKey(const ValueKey('c'))).subtitle,
        isNull,
      );
      expect(find.byIcon(AppIcons.devices), findsNWidgets(3));
      expect(find.text('Device CCCC CCCC'), findsOneWidget);
      expect(find.text('cc' * 32), findsNothing);
    },
  );
  testWidgets(
    'current name, chip, platform and added dates preserve their order',
    (tester) async {
      await pump(tester, [
        E2eDeviceRow(
          id: 'a',
          fingerprint: 'aa' * 32,
          current: true,
          name: 'Local laptop',
          platform: 'windows',
          addedAt: DateTime(2026, 4, 12),
          lastSeenAt: now,
        ),
        E2eDeviceRow(
          id: 'b',
          fingerprint: 'bb' * 32,
          current: false,
          platform: 'ios',
          addedAt: DateTime(2025, 4, 12),
        ),
      ]);
      expect(find.text('Local laptop'), findsOneWidget);
      expect(
        tester.widget<PillChip>(find.byType(PillChip)).label,
        'This device',
      );
      expect(find.text('Windows · Added Apr 12'), findsOneWidget);
      expect(find.text('iOS · Added Apr 12, 2025'), findsOneWidget);
      expect(find.textContaining('Online'), findsNothing);
      expect(find.byIcon(AppIcons.computer), findsOneWidget);
      expect(find.byIcon(AppIcons.smartphone), findsOneWidget);
    },
  );
  testWidgets(
    'long names and current chip retain layout at 200 percent on phone',
    (tester) async {
      tester.view.physicalSize = const Size(360, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await pump(tester, [
        E2eDeviceRow(
          id: 'a',
          fingerprint: 'aa' * 32,
          current: true,
          name: 'A very long local computer name ' * 2,
          platform: 'linux',
        ),
        E2eDeviceRow(
          id: 'b',
          fingerprint: 'bb' * 32,
          current: false,
          name: 'A very long remote computer name ' * 2,
          platform: 'macos',
          lastSeenAt: now,
        ),
      ], scale: 2);
      expect(find.byType(PillChip), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(
        tester
            .getSize(find.widgetWithIcon(IconButton, Icons.link_off))
            .shortestSide,
        greaterThanOrEqualTo(44),
      );
    },
  );
  testWidgets('Traditional Chinese dates use the locale short date', (
    tester,
  ) async {
    await pump(
      tester,
      [
        E2eDeviceRow(
          id: 'a',
          fingerprint: 'aa' * 32,
          current: false,
          addedAt: DateTime(2025, 4, 12),
        ),
      ],
      locale: const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
    );
    expect(tester.takeException(), isNull);
    expect(find.textContaining('2025'), findsOneWidget);
  });
}

class _DeferredProfiles extends _Rows implements E2eDeviceProfileActions {
  _DeferredProfiles({this.failReload = false}) : super(const []);
  final bool failReload;
  final profiles = Completer<void>();
  var refreshes = 0;
  var enriched = false;
  @override
  Future<void> refreshProfiles() async {
    refreshes++;
    await profiles.future;
    enriched = true;
  }

  @override
  Future<List<E2eDeviceRow>> load() async {
    if (enriched && failReload) throw StateError('PRIVATE RELOAD');
    return [
      E2eDeviceRow(
        id: 'peer',
        fingerprint: 'bb' * 32,
        current: false,
        name: enriched ? 'PRIVATE PEER' : null,
      ),
    ];
  }
}

class _RacingProfiles extends _DeferredProfiles {
  final reload = Completer<void>();
  bool blocked = false, revoked = false;

  @override
  Future<List<E2eDeviceRow>> load() async {
    final rows = revoked ? <E2eDeviceRow>[] : await super.load();
    if (enriched && !blocked) {
      blocked = true;
      await reload.future;
    }
    return rows;
  }

  @override
  Future<E2eDeviceChange> revoke(String endpoint) async {
    revoked = true;
    return E2eDeviceChange.applied;
  }
}

class _Rows implements E2eDeviceActions, E2eTrustedDeviceActions {
  _Rows(this.rows);
  @override
  Future<E2eAddAuthority> authority() async => E2eAddAuthority.allowed;
  @override
  Stream<void> get authorityChanges => const Stream.empty();
  @override
  Future<bool> cancellationPending() async => false;
  @override
  Future<bool> closeOffer() async => true;
  final List<E2eDeviceRow> rows;
  @override
  Future<List<E2eDeviceRow>> load() async => rows;
  @override
  Future<E2eDeviceChange> revoke(String endpoint) async =>
      E2eDeviceChange.unknown;
}

class _LiveProfiles extends _Rows implements E2eDeviceProfileActions {
  _LiveProfiles(this.now) : super(const []);
  final DateTime Function() now;
  final membership = StreamController<void>.broadcast();
  bool peer = false;
  int revision = 1;
  DateTime? seen;
  Completer<void>? pending;
  int reads = 0;
  @override
  Stream<void> get authorityChanges => membership.stream;
  @override
  Future<void> refreshProfiles() async {
    reads++;
    await pending?.future;
  }

  @override
  Future<List<E2eDeviceRow>> load() async => [
    E2eDeviceRow(
      id: 'self',
      fingerprint: 'bb' * 32,
      current: true,
      membershipHash: '$revision',
    ),
    if (peer)
      E2eDeviceRow(
        id: 'peer',
        fingerprint: 'aa' * 32,
        current: false,
        lastSeenAt: seen,
      ),
  ];
}

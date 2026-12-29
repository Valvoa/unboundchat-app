// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/presentation/hermes_transport_indicator.dart';
import 'package:unboundchat/features/e2e/presentation/migration_screen.dart';
import 'package:unboundchat/features/hermes/data/hermes_simple_mode_notice_store.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_simple_mode_sheet.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_app.dart';

void main() {
  late List<String> lines;
  setUp(() async {
    await initTestPreferences();
    FlutterSecureStorage.setMockInitialValues({});
    lines = [];
    AppLogger.instance.installSessionSink(lines.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  Future<void> pump(
    WidgetTester tester, {
    Map<String, dynamic> pins = const {},
    bool auto = false,
    List<Override> overrides = const [],
    String gatewayId = 'simple',
    Future<Map<String, dynamic>>? pendingPins,
    Future<Map<String, dynamic>> Function()? loadPins,
  }) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          hermesE2eGatewaysProvider.overrideWith(
            (ref) => loadPins?.call() ?? pendingPins ?? Future.value(pins),
          ),
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.unconfigured,
          ),
          hermesManagementRemoteRepositoryProvider.overrideWithValue(null),
          hermesCachedManagementTopologyProvider.overrideWith(
            (ref) => Stream.value(HermesCachedManagementTopology(const [])),
          ),
          ...overrides,
        ],
        child: Scaffold(
          appBar: AppBar(
            actions: [
              HermesTransportIndicator(
                gatewayId: gatewayId,
                showNoticeAutomatically: auto,
              ),
            ],
          ),
          body: const Text('Chat remains mounted'),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  void logged(String operation, String action, {String? source}) {
    expect(
      lines.where(
        (line) =>
            line.contains('event=ui.$operation.observed') &&
            line.contains('action=$action') &&
            (source == null || line.contains('source=$source')),
      ),
      hasLength(1),
    );
  }

  testWidgets('header modes log resolution once, including unknown causes', (
    tester,
  ) async {
    final pending = Completer<Map<String, dynamic>>();
    await pump(tester, pendingPins: pending.future);
    expect(
      lines,
      contains(
        allOf(
          contains('hermes_header_mode.observed'),
          contains('mode=unknown'),
          contains('reason=pins_loading'),
        ),
      ),
    );
    pending.completeError(StateError('private-canary'));
    await tester.pumpAndSettle();
    expect(
      lines,
      contains(
        allOf(
          contains('hermes_header_mode.observed'),
          contains('reason=pins_error'),
          contains('errorCode=agent_selection_unavailable'),
          contains('errorRuntimeType=StateError'),
        ),
      ),
    );
    await pump(tester, gatewayId: 'encrypted', pins: {'encrypted': {}});
    expect(
      lines,
      contains(
        allOf(
          contains('hermes_header_mode.observed'),
          contains('mode=encrypted'),
        ),
      ),
    );
    await pump(
      tester,
      pins: {
        'encrypted': {'legacySource': 'simple'},
      },
    );
    expect(
      lines,
      contains(
        allOf(
          contains('hermes_header_mode.observed'),
          contains('mode=legacy_history'),
        ),
      ),
    );
    await pump(
      tester,
      overrides: [
        hermesSimpleModeEligibleProvider(
          'simple',
        ).overrideWith((_) async => true),
      ],
    );
    expect(
      lines,
      contains(
        allOf(contains('hermes_header_mode.observed'), contains('mode=simple')),
      ),
    );
    final count = lines
        .where((l) => l.contains('hermes_header_mode.observed'))
        .length;
    await tester.pump();
    await tester.pump();
    expect(
      lines.where((l) => l.contains('hermes_header_mode.observed')),
      hasLength(count),
    );
    await pump(
      tester,
      overrides: [
        hermesSimpleModeEligibleProvider(
          'simple',
        ).overrideWith((_) async => false),
      ],
    );
    expect(
      lines,
      contains(
        allOf(
          contains('hermes_header_mode.observed'),
          contains('reason=eligibility_unavailable'),
        ),
      ),
    );
    expect(lines.join(), isNot(contains('private-canary')));
  });

  testWidgets('local pins select lock, history, or no simple icon', (
    tester,
  ) async {
    await pump(tester, gatewayId: 'encrypted', pins: {'encrypted': {}});
    expect(find.byIcon(AppIcons.lock), findsOneWidget);
    expect(find.byType(IconButton), findsNothing);
    await pump(
      tester,
      pins: {
        'encrypted': {'legacySource': 'simple'},
      },
    );
    expect(find.byIcon(AppIcons.history), findsOneWidget);
    expect(find.byType(IconButton), findsNothing);
    await pump(tester);
    expect(
      find.descendant(
        of: find.byType(HermesTransportIndicator),
        matching: find.byType(Icon),
      ),
      findsNothing,
    );
    expect(find.byType(IconButton), findsNothing);
  });

  for (final error in [false, true]) {
    testWidgets('pins ${error ? 'error' : 'loading'} show nothing', (
      tester,
    ) async {
      final pins = Completer<Map<String, dynamic>>();
      await pump(tester, auto: true, pendingPins: pins.future);
      expect(find.byType(HermesSimpleModeSheet), findsNothing);
      expect(find.byIcon(AppIcons.lock), findsNothing);
      expect(
        lines.where((l) => l.contains('hermes_simple_mode_notice')),
        isEmpty,
      );
      expect(
        (await SharedPreferences.getInstance()).getBool(
          HermesSimpleModeNoticeStore.storageKey,
        ),
        isNull,
      );
      if (error) {
        pins.completeError(StateError('pin unavailable'));
        await tester.pumpAndSettle();
        expect(find.byType(HermesSimpleModeSheet), findsNothing);
        expect(
          lines.where((l) => l.contains('hermes_simple_mode_notice')),
          isEmpty,
        );
      } else {
        pins.complete({});
        await tester.pumpAndSettle();
        expect(find.byType(HermesSimpleModeSheet), findsOneWidget);
        logged('hermes_simple_mode_notice', 'shown', source: 'auto');
      }
    });
  }

  testWidgets('refresh never opens automatic notice from stale simple pins', (
    tester,
  ) async {
    final initial = Completer<Map<String, dynamic>>();
    var request = initial.future;
    final access = LocalDataPartitionAccessNotifier();
    await pump(
      tester,
      auto: true,
      loadPins: () => request,
      overrides: [localDataPartitionAccessProvider.overrideWith(() => access)],
    );
    expect(find.byType(HermesSimpleModeSheet), findsNothing);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HermesTransportIndicator)),
    );
    access.setAccess(LocalDataPartitionAccess.switching);
    initial.complete({});
    await tester.pumpAndSettle();
    final pending = Completer<Map<String, dynamic>>();
    request = pending.future;
    container.invalidate(hermesE2eGatewaysProvider);
    access.setAccess(LocalDataPartitionAccess.ready);
    await tester.pump();
    expect(find.byType(HermesSimpleModeSheet), findsNothing);
    expect(
      lines.where((l) => l.contains('hermes_simple_mode_notice')),
      isEmpty,
    );
    pending.completeError(StateError('pin refresh unavailable'));
    await tester.pumpAndSettle();
    expect(find.byType(HermesSimpleModeSheet), findsNothing);
    expect(
      lines.where((l) => l.contains('hermes_simple_mode_notice')),
      isEmpty,
    );
    expect(
      (await SharedPreferences.getInstance()).getBool(
        HermesSimpleModeNoticeStore.storageKey,
      ),
      isNull,
    );
  });

  testWidgets('auto notice shows once per identity and survives restart', (
    tester,
  ) async {
    await pump(tester, auto: true);
    expect(find.text('Chat remains mounted'), findsOneWidget);
    expect(find.byType(HermesSimpleModeSheet), findsOneWidget);
    logged('hermes_simple_mode_notice', 'shown', source: 'auto');
    await tester.tap(find.text('Keep Simple mode'));
    await tester.pumpAndSettle();
    expect(find.byType(HermesSimpleModeSheet), findsNothing);
    expect(find.text('Chat remains mounted'), findsOneWidget);
    logged('hermes_simple_mode_notice', 'kept', source: 'auto');
    final context = tester.element(find.byType(HermesTransportIndicator));
    final container = ProviderScope.containerOf(context);
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('second-identity'));
    await tester.pumpAndSettle();
    expect(find.byType(HermesSimpleModeSheet), findsOneWidget);
    await tester.tap(find.text('Keep Simple mode'));
    await tester.pumpAndSettle();
    // A new container has no in-memory claim; only the persisted flag remains.
    await tester.pumpWidget(const SizedBox());
    await pump(tester, auto: true, gatewayId: 'another-simple');
    expect(find.byType(HermesSimpleModeSheet), findsNothing);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getBool(HermesSimpleModeNoticeStore.storageKey), isTrue);
    expect(
      preferences.getBool(
        localDataPreferenceKey(
          LocalDataIdentity.authenticated('second-identity'),
          HermesSimpleModeNoticeStore.storageKey,
        ),
      ),
      isTrue,
    );
  });

  testWidgets('automatic Turn on keeps the saved acknowledgement', (
    tester,
  ) async {
    await pump(tester, auto: true);
    logged('hermes_simple_mode_notice', 'shown', source: 'auto');
    await tester.tap(find.text('Turn on end-to-end encryption'));
    await tester.pumpAndSettle();
    logged('hermes_simple_mode_notice', 'turn_on', source: 'auto');
    expect(find.byType(HermesSimpleModeSheet), findsNothing);
    final screen = tester.widget<HermesE2eMigrationScreen>(
      find.byType(HermesE2eMigrationScreen),
    );
    expect(screen.legacyGatewayId, 'simple');
    expect(screen.label, 'Hermes');
    await pump(tester, auto: true);
    expect(find.byType(HermesSimpleModeSheet), findsNothing);
  });

  testWidgets('notice waits for the active local partition', (tester) async {
    final access = LocalDataPartitionAccessNotifier();
    await pump(
      tester,
      auto: true,
      overrides: [localDataPartitionAccessProvider.overrideWith(() => access)],
    );
    // The initial ready partition shows once; switching must not consume the
    // next identity's disclosure before that identity is ready.
    await tester.tap(find.text('Keep Simple mode'));
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HermesTransportIndicator)),
    );
    access.setAccess(LocalDataPartitionAccess.switching);
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('preparing-identity'));
    await tester.pumpAndSettle();
    expect(find.byType(HermesSimpleModeSheet), findsNothing);
    access.setAccess(LocalDataPartitionAccess.ready);
    await tester.pumpAndSettle();
    expect(find.byType(HermesSimpleModeSheet), findsOneWidget);
  });

  for (final pins in <Map<String, dynamic>>[
    {'simple': {}},
    {
      'encrypted': {'legacySource': 'simple'},
    },
  ]) {
    testWidgets('encrypted or history chat never gets automatic notice $pins', (
      tester,
    ) async {
      await pump(tester, auto: true, pins: pins);
      expect(find.byType(HermesSimpleModeSheet), findsNothing);
      expect(
        lines.where((l) => l.contains('hermes_simple_mode_notice')),
        isEmpty,
      );
    });
  }

  testWidgets('new-agent default never shows automatically', (tester) async {
    await pump(tester);
    expect(find.byType(HermesSimpleModeSheet), findsNothing);
    expect(
      (await SharedPreferences.getInstance()).getBool(
        HermesSimpleModeNoticeStore.storageKey,
      ),
      isNull,
    );
  });

  testWidgets('pending read cannot show for a new identity', (tester) async {
    final pending = Completer<SharedPreferences>();
    await pump(
      tester,
      auto: true,
      overrides: [
        localDataSharedPreferencesProvider(
          const LocalDataIdentity.guest(),
        ).overrideWithValue(pending.future),
      ],
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HermesTransportIndicator)),
    );
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('next'));
    await tester.pumpAndSettle();
    pending.complete(await SharedPreferences.getInstance());
    await tester.pumpAndSettle();
    expect(lines.where((l) => l.contains('action=shown')), hasLength(1));
    expect(
      (await SharedPreferences.getInstance()).getBool(
        HermesSimpleModeNoticeStore.storageKey,
      ),
      isNull,
    );
  });

  for (final write in [false, true]) {
    testWidgets('preference ${write ? 'write' : 'read'} failure is logged', (
      tester,
    ) async {
      await pump(
        tester,
        auto: true,
        overrides: [
          localDataSharedPreferencesProvider(
            const LocalDataIdentity.guest(),
          ).overrideWith((ref) async {
            if (!write) throw StateError('private-canary');
            return _RefusingPreferences();
          }),
        ],
      );
      expect(
        lines.where(
          (l) =>
              l.contains('event=ui.hermes_simple_mode_preference.failed') &&
              l.contains('errorType=StateError') &&
              l.contains('errorCode='),
        ),
        hasLength(1),
      );
      expect(lines.join(), isNot(contains('private-canary')));
      expect(
        find.byType(HermesSimpleModeSheet),
        write ? findsOneWidget : findsNothing,
      );
    });
  }
}

class _RefusingPreferences implements SharedPreferences {
  @override
  bool? getBool(String key) => null;
  @override
  Future<bool> setBool(String key, bool value) async => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

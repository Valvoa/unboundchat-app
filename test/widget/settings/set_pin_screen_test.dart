// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart';
import 'package:unboundchat/features/settings/presentation/screens/app_lock_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/set_pin_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/pin_pad.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/test_app.dart';

class _PinService extends AppLockService {
  _PinService({
    this.initialMode = AppLockMode.disabled,
    this.modeCompletion,
    this.pinCompletion,
  }) : super(
         secureStorage: SecureStorageService(
           argon2idParameters: const crypto_isolate.Argon2idParameters(
             memoryKiB: 64,
             iterations: 1,
             parallelism: 1,
           ),
         ),
       );

  Future<AppLockPinChangeProof?>? verification;
  @override
  Future<AppLockPinChangeProof?> authorizePinChange(
    String pin, {
    bool Function()? requestIsCurrent,
  }) => verification = super.authorizePinChange(
    pin,
    requestIsCurrent: requestIsCurrent,
  );

  final AppLockMode initialMode;
  final Completer<void>? modeCompletion;
  final Completer<bool>? pinCompletion;
  String? savedPin;
  bool? setupIntent;
  int saves = 0;
  int discards = 0;
  int modeChanges = 0;

  @override
  AppLockState build() => AppLockState(
    settings: AppLockSettings(mode: initialMode),
    isResolved: true,
  );

  @override
  Future<bool> setPin(
    String pin, {
    bool forSetup = false,
    AppLockPinChangeProof? changeProof,
    bool Function()? requestIsCurrent,
  }) async {
    if (!forSetup) expect(changeProof, isNotNull);
    saves++;
    savedPin = pin;
    setupIntent = forSetup;
    return await pinCompletion?.future ?? true;
  }

  @override
  Future<void> setMode(AppLockMode mode) async {
    await modeCompletion?.future;
    modeChanges++;
    state = state.copyWith(settings: AppLockSettings(mode: mode));
  }

  @override
  Future<void> discardUnconfirmedPinSetup() async {
    discards++;
  }
}

class _DesktopPinShell extends StatefulWidget {
  const _DesktopPinShell();

  @override
  State<_DesktopPinShell> createState() => _DesktopPinShellState();
}

class _DesktopPinShellState extends State<_DesktopPinShell> {
  var _paneKey = GlobalKey<NavigatorState>();

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Row(
      children: [
        SizedBox(
          width: 200,
          child: TextButton(
            onPressed: () =>
                setState(() => _paneKey = GlobalKey<NavigatorState>()),
            child: const Text('Rail'),
          ),
        ),
        Expanded(
          child: Navigator(
            key: _paneKey,
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => const AppLockSettingsScreen(),
            ),
          ),
        ),
      ],
    ),
  );
}

void main() {
  final l10n = AppLocalizationsEn();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final secure = <String, String>{};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          (call) async {
            final arguments = call.arguments as Map;
            final key = arguments['key'] as String?;
            if (call.method == 'read') return secure[key];
            if (call.method == 'write') {
              secure[key!] = arguments['value'] as String;
            }
            if (call.method == 'delete') {
              secure.remove(key);
            }
            return null;
          },
        );
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          null,
        );
  });
  Future<void> installCurrentPin(WidgetTester tester) => tester.runAsync(
    () async {
      // The presentation fake inherits the real authorizer and secure backend.
      final storage = SecureStorageService(
        argon2idParameters: const crypto_isolate.Argon2idParameters(
          memoryKiB: 64,
          iterations: 1,
          parallelism: 1,
        ),
      );
      await storage.saveAppLockPinVerifier('1234');
    },
  );

  Future<void> pumpScreen(
    WidgetTester tester,
    _PinService service, {
    bool forSetup = true,
  }) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [appLockServiceProvider.overrideWith(() => service)],
        child: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<bool>(
                  builder: (_) => SetPinScreen(forSetup: forSetup),
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  Future<void> enter(WidgetTester tester, String pin) async {
    for (final digit in pin.split('')) {
      await tester.tap(find.text(digit));
      await tester.pump();
    }
    final action = find.text(
      find.text(l10n.next).evaluate().isNotEmpty ? l10n.next : l10n.save,
    );
    await tester.ensureVisible(action);
    if (find.text(l10n.enterYourPin).evaluate().isNotEmpty) {
      final container = ProviderScope.containerOf(
        tester.element(find.byType(SetPinScreen)),
      );
      final service =
          container.read(appLockServiceProvider.notifier) as _PinService;
      // Native Argon2 preparation must start in the real async Zone as well
      // as settle there; awaiting a fake-Zone Future cannot advance its work.
      await tester.runAsync(() async {
        await tester.tap(action);
        await service.verification;
      });
    } else {
      await tester.tap(action);
    }
    await tester.pumpAndSettle();
  }

  testWidgets('matching PIN saves once with setup intent and enables lock', (
    tester,
  ) async {
    final service = _PinService();
    await pumpScreen(tester, service);
    await enter(tester, '1234');
    expect(find.text(l10n.confirmPinTitle), findsOneWidget);
    await enter(tester, '1234');
    expect(service.savedPin, '1234');
    expect(service.setupIntent, isTrue);
    expect(service.modeChanges, 1);
  });

  testWidgets('mismatch shakes, clears confirmation and never saves', (
    tester,
  ) async {
    final service = _PinService();
    await pumpScreen(tester, service);
    await enter(tester, '1234');
    await enter(tester, '5678');
    expect(find.text(l10n.pinsDoNotMatch), findsOneWidget);
    expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 0);
    expect(service.saves, 0);
    expect(service.modeChanges, 0);
  });

  testWidgets('mismatch message is announced to screen readers', (
    tester,
  ) async {
    final service = _PinService();
    await pumpScreen(tester, service);
    final semantics = tester.ensureSemantics();
    await enter(tester, '1234');
    await enter(tester, '5678');
    expect(
      tester
          .getSemantics(find.text(l10n.pinsDoNotMatch))
          .flagsCollection
          .isLiveRegion,
      isTrue,
    );
    semantics.dispose();
  });

  testWidgets('cancel during confirmation leaves previous state', (
    tester,
  ) async {
    final service = _PinService();
    await pumpScreen(tester, service);
    await enter(tester, '1234');
    await tester.tap(find.text(l10n.cancel).last);
    await tester.pumpAndSettle();
    expect(service.saves, 0);
    expect(service.modeChanges, 0);
    expect(service.discards, 1);
    expect(service.state.settings.mode, AppLockMode.disabled);
  });

  testWidgets('back from confirmation clears both entries', (tester) async {
    final service = _PinService();
    await pumpScreen(tester, service);
    await enter(tester, '1234');
    await tester.tap(find.text(l10n.back));
    await tester.pumpAndSettle();
    expect(find.text(l10n.setPin), findsOneWidget);
    expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 0);
    await tester.tap(find.text(l10n.cancel));
    await tester.pumpAndSettle();
    expect(service.saves, 0);
    expect(service.modeChanges, 0);
  });

  testWidgets('Escape goes back, then cancels without saving', (tester) async {
    final service = _PinService();
    await pumpScreen(tester, service);
    await enter(tester, '1234');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text(l10n.setPin), findsOneWidget);
    expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(SetPinScreen), findsNothing);
    expect(service.saves, 0);
    expect(service.discards, 1);
  });

  testWidgets('setup cannot leave during the final mode commit', (
    tester,
  ) async {
    final modeCompletion = Completer<void>();
    final service = _PinService(modeCompletion: modeCompletion);
    await pumpScreen(tester, service);
    await enter(tester, '1234');
    await enter(tester, '1234');
    expect(find.byType(SetPinScreen), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, l10n.cancel))
          .onPressed,
      isNull,
    );
    modeCompletion.complete();
    await tester.pumpAndSettle();
    expect(service.modeChanges, 1);
    expect(service.discards, 0);
    expect(find.byType(SetPinScreen), findsNothing);
  });

  testWidgets('change PIN keeps replacement intent', (tester) async {
    await installCurrentPin(tester);
    final service = _PinService(initialMode: AppLockMode.pin);
    await pumpScreen(tester, service, forSetup: false);
    await enter(tester, '1234');
    await enter(tester, '567890');
    await enter(tester, '567890');
    expect(service.savedPin, '567890');
    expect(service.setupIntent, isFalse);
    expect(service.modeChanges, 0);
  });

  testWidgets('backgrounding setup clears both PIN entries', (tester) async {
    final service = _PinService();
    await pumpScreen(tester, service);
    await enter(tester, '1234');
    await tester.tap(find.text('5'));
    await tester.pump();
    expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 1);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(find.text(l10n.setPin), findsOneWidget);
    expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await enter(tester, '5678');
    expect(find.text(l10n.confirmPinTitle), findsOneWidget);
    expect(service.saves, 0);
  });

  testWidgets('backgrounding during the mismatch shake keeps the pad locked', (
    tester,
  ) async {
    final service = _PinService();
    await pumpScreen(tester, service);
    await enter(tester, '1234');
    for (final digit in '5678'.split('')) {
      await tester.tap(find.text(digit));
      await tester.pump();
    }
    await tester.tap(find.text(l10n.save));
    await tester.pump();
    expect(find.text(l10n.pinsDoNotMatch), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.tap(find.text('9'));
    await tester.pump();
    expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 0);
    await tester.pumpAndSettle();
    expect(find.text(l10n.setPin), findsOneWidget);
    await tester.tap(find.text('9'));
    await tester.pump();
    expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 1);
    expect(service.saves, 0);
  });

  testWidgets('desktop PIN route covers rail during a pending change', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await installCurrentPin(tester);
    final root = GlobalKey<NavigatorState>();
    final pending = Completer<bool>();
    final service = _PinService(
      initialMode: AppLockMode.pin,
      pinCompletion: pending,
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appLockServiceProvider.overrideWith(() => service)],
        child: MaterialApp(
          navigatorKey: root,
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const _DesktopPinShell(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.changePin));
    await tester.pumpAndSettle();
    expect(
      identical(
        Navigator.of(tester.element(find.byType(SetPinScreen))),
        root.currentState,
      ),
      isTrue,
    );
    expect(tester.getSize(find.byType(SetPinScreen)).width, 1280);
    await enter(tester, '1234');
    await enter(tester, '1234');
    await enter(tester, '1234');
    await tester.tap(
      find.text('Rail', skipOffstage: false),
      warnIfMissed: false,
    );
    await tester.pump();
    expect(find.byType(SetPinScreen), findsOneWidget);
    pending.complete(true);
    await tester.pumpAndSettle();
  });

  testWidgets('setup timeout blocks a retry and permits cancellation', (
    tester,
  ) async {
    final pending = Completer<bool>();
    final service = _PinService(pinCompletion: pending);
    await pumpScreen(tester, service);
    await enter(tester, '1234');
    await enter(tester, '1234');
    await tester.pump(
      InteractionBudgets.storage + const Duration(milliseconds: 1),
    );
    await tester.pumpAndSettle();
    expect(find.text(l10n.appLockPinChangeOutcomeUnknown), findsOneWidget);
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNull,
    );
    expect(tester.widget<PinPad>(find.byType(PinPad)).enabled, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit5, character: '5');
    await tester.pump();
    expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 0);
    expect(service.saves, 1);
    await tester.tap(find.text(l10n.cancel).first);
    await tester.pumpAndSettle();
    expect(find.byType(SetPinScreen), findsNothing);
    expect(service.discards, 1);
    pending.complete(true);
    await tester.pump();
  });

  testWidgets('hardware keys work and PIN is absent from semantics', (
    tester,
  ) async {
    final service = _PinService();
    await pumpScreen(tester, service);
    final handle = tester.ensureSemantics();
    for (final digit in '1234'.split('')) {
      await tester.sendKeyEvent(LogicalKeyboardKey.digit1, character: digit);
      await tester.pump();
    }
    expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 4);
    expect(find.bySemanticsLabel('4 of 6 digits entered'), findsOneWidget);
    expect(
      tester.getSemantics(find.byType(PinPad)).toString(),
      isNot(contains('1234')),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text(l10n.confirmPinTitle), findsOneWidget);
    handle.dispose();
  });
}

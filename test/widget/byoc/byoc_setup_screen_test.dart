// SPDX-License-Identifier: MIT
import 'package:go_router/go_router.dart';
import 'dart:io';
import 'dart:ui' as ui;

import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_scaffold.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/features/byoc/presentation/byoc_setup_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';

import '../../helpers/open_rail_touch_target_guideline.dart';
import '../../helpers/model_access_fake.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/presentation/widgets/helper_model_picker_sheet.dart';
import '../../helpers/design_golden_harness.dart';
import '../../unit/features/byoc/fixtures.dart';

ThemeData previewTheme(int accent, Brightness brightness) {
  final base = AppTheme.fromSeed(AccentPresets.all[accent].color, brightness);
  const fallback = ['ByocArabic', 'NotoColorEmoji'];
  ButtonStyle? withFallback(ButtonStyle? style) => style?.copyWith(
    textStyle: WidgetStatePropertyAll(
      style.textStyle?.resolve({})?.copyWith(fontFamilyFallback: fallback),
    ),
  );
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamilyFallback: fallback),
    filledButtonTheme: FilledButtonThemeData(
      style: withFallback(base.filledButtonTheme.style),
    ),
    textButtonTheme: TextButtonThemeData(
      style: withFallback(base.textButtonTheme.style),
    ),
  );
}

Future<void> loadPreviewFonts() async {
  await loadDesignGoldenFonts();
  // Flutter tests have no OS font fallback. Use the runner's Arabic font when
  // present, without adding a production dependency or requiring a download.
  final font = File(
    '/usr/share/fonts/truetype/noto/NotoSansArabic-Regular.ttf',
  );
  if (!font.existsSync()) return;
  final loader = FontLoader('ByocArabic');
  loader.addFont(Future.value(ByteData.sublistView(await font.readAsBytes())));
  await loader.load();
}

Future<void> pumpSetup(
  WidgetTester tester,
  ByocSetupController controller, {
  double width = 390,
  double scale = 1,
  Brightness brightness = Brightness.light,
  Locale locale = const Locale('en'),
  bool reducedMotion = false,
  int accent = 0,
  VoidCallback? onConversations,
  bool hasSavedKey = false,
  UnifiedModel? selectedModel,
}) async {
  PlatformUI.debugIsDesktopOverride = width >= 1000;
  addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
  tester.view.physicalSize = Size(width, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final router = GoRouter(
    routes: [
      GoRoute(
        path: '/',
        builder: (_, _) => ByocSetupScreen(
          controller: controller,
          onConversations: onConversations ?? () {},
        ),
      ),
      GoRoute(
        path: '/chat/new',
        builder: (_, state) => Text(state.uri.toString()),
      ),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        selectedModelProvider.overrideWithValue(selectedModel),
        modelsNotifierProvider.overrideWith(SetupModelsNotifier.new),
        hasSavedAgentOpenRouterKeyProvider.overrideWith(
          (_) async => hasSavedKey,
        ),
      ],
      child: RepaintBoundary(
        key: const ValueKey('byoc-preview'),
        child: MaterialApp.router(
          routerConfig: router,
          debugShowCheckedModeBanner: false,
          theme: previewTheme(accent, brightness),
          locale: locale,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              disableAnimations: reducedMotion,
            ),
            child: child!,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> enterToken(WidgetTester tester, {bool remember = false}) async {
  await tester.enterText(
    find.byKey(const ValueKey('byoc-token')),
    'token-canary',
  );
  if (remember) await tester.tap(find.byKey(const ValueKey('byoc-remember')));
  final validate = find.byKey(const ValueKey('byoc-validate'));
  await tester.ensureVisible(validate);
  await tester.tap(validate);
  await tester.pumpAndSettle();
  final next = find.byKey(const ValueKey('byoc-model-continue'));
  if (next.evaluate().isNotEmpty) {
    await tester.enterText(
      find.byKey(const ValueKey('model-access-key')),
      'pasted-key-canary',
    );
    await tester.pumpAndSettle();
    await chooseCatalogModel(tester);
    await tester.ensureVisible(next);
    await tester.tap(next);
    await tester.pumpAndSettle();
  }
}

Future<void> chooseCatalogModel(WidgetTester tester) async {
  final row = find.byKey(const ValueKey('model-access-model'));
  await tester.ensureVisible(row);
  await tester.tap(row);
  await tester.pumpAndSettle();
  expect(find.byType(HelperModelPickerSheet), findsOneWidget);
  expect(find.text(setupDirectModel.name), findsNothing);
  final model = find.byKey(ValueKey(setupCatalogModel.uniqueKey));
  await tester.ensureVisible(model);
  await tester.tap(model);
  await tester.pumpAndSettle();
}

Future<void> capture(WidgetTester tester, String name) async {
  if (Platform.environment['BYOC_CAPTURE'] != '1') return;
  final boundary = tester.firstRenderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('byoc-preview')),
  );
  await tester.runAsync(() async {
    final picture = await boundary.toImage(pixelRatio: 1);
    try {
      final bytes = await picture.toByteData(format: ui.ImageByteFormat.png);
      final file = File('build/p9-polish-preview/$name.png');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      picture.dispose();
    }
  });
}

void main() {
  setUpAll(loadPreviewFonts);
  for (final (error, text) in <(LoggableError, String)>[
    (
      const ByocException(
        ByocFailure.agentLimitReached,
        httpStatus: 429,
        relayError: BootRelayError.quotaExceeded,
      ),
      'This account has reached its agent limit. Remove an agent you no longer use in Settings → Agents, then try again.',
    ),
    (
      const BootAdmissionException(BootAdmissionFailure.deviceQuota),
      'This phone has reached its limit for new agents. Remove an agent you no longer use, or try again tomorrow.',
    ),
    (
      const BootAdmissionException(BootAdmissionFailure.networkQuota),
      'Too many new agents were set up from this network. Try again later.',
    ),
    (
      const BootAdmissionException(BootAdmissionFailure.globalQuota),
      'Setting up agents without an account is paused for today. Try again tomorrow.',
    ),
  ]) {
    for (final brightness in Brightness.values) {
      testWidgets(
        'BYOC admission ${error.errorCode} shows specific recovery $brightness',
        (tester) async {
          final fixture = SetupFixture();
          final controller = ByocSetupController(
            store: fixture.store,
            clients: {CloudChoice.hetzner: fixture.cloud},
            tokens: fixture.tokens,
            reachability: fixture.reachability,
            bootstrap: (_, _) async => throw error,
          );
          addTearDown(controller.dispose);
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          await controller.initialize();
          controller.choose(CloudChoice.hetzner);
          await controller.validateToken('private-token', remember: false);
          await chooseFixtureModel(controller);
          await controller.confirmCreate(confirmed: true);
          await pumpSetup(
            tester,
            controller,
            brightness: brightness,
            reducedMotion: true,
          );
          expect(find.text(text), findsOneWidget);
          expect(fixture.cloud.serverCreates, 0);
          expect(
            logs,
            contains(
              allOf(
                contains('operation=byoc_outcome'),
                contains('errorCode=${error.errorCode}'),
                contains('errorRuntimeType='),
              ),
            ),
          );
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets('explicit create click is the only path that spends', (
    tester,
  ) async {
    final fixture = SetupFixture();
    final controller = fixture.controller();
    addTearDown(controller.dispose);
    var openedConversations = false;
    await pumpSetup(
      tester,
      controller,
      onConversations: () => openedConversations = true,
    );
    await tester.tap(find.text('Hetzner'));
    await tester.pumpAndSettle();
    final semantics = tester.ensureSemantics();
    expect(
      tester
          .getSemantics(find.byKey(const ValueKey('byoc-remember')))
          .getSemanticsData()
          .flagsCollection
          .isToggled,
      Tristate.isFalse,
    );
    expect(
      tester.widget<TextField>(find.byType(TextField)).obscureText,
      isTrue,
    );
    await enterToken(tester);
    expect(fixture.tokens.writes, 0);
    expect(controller.selected!.size, 'compact');
    expect(find.textContaining('3.00'), findsWidgets);
    expect(fixture.cloud.serverCreates, 0);
    final confirm = find.byKey(const ValueKey('byoc-confirm-create'));
    await tester.ensureVisible(confirm);
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(fixture.cloud.serverCreates, 1);
    expect(find.text('Your server is ready'), findsOneWidget);
    expect(find.text('Pair this device'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('byoc-start-chatting')));
    expect(openedConversations, isTrue);
    await tester.pumpAndSettle();
    expect(find.textContaining('/chat/new?gateway=gw-byoc-'), findsOneWidget);
    expect(find.textContaining('autofocus=true'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets(
    'restart paints known resources before token entry; no new create',
    (tester) async {
      final fixture = SetupFixture();
      fixture.cloud.server = const CloudServer(
        '42',
        CloudServerStatus.starting,
      );
      fixture.store.state = ProvisioningState(
        plan: ProvisioningPlan(
          operationId: '0123456789abcdef',
          provider: ByocProvider.hetzner,
          location: 'fsn1',
          serverType: 'cx23',
          image: 'ubuntu-24.04',
        ),
        phase: ProvisioningPhase.waitingBoot,
        serverId: '42',
        firewallId: '7',
      );
      final controller = fixture.controller();
      addTearDown(controller.dispose);
      await pumpSetup(tester, controller);
      expect(find.text('42'), findsOneWidget);
      expect(find.text('Start the server'), findsOneWidget);
      expect(controller.progress, SetupProgress.booting);
      expect(fixture.cloud.serverCreates, 0);
      await enterToken(tester);
      expect(find.text('Your server is ready'), findsOneWidget);
      expect(fixture.cloud.serverCreates, 0);
    },
  );

  testWidgets(
    'cancel needs a second explicit click; keeps and then deletes server',
    (tester) async {
      final fixture = SetupFixture();
      final controller = fixture.controller();
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('token-canary', remember: false);
      await chooseFixtureModel(controller);
      fixture.cloud.boot = () async =>
          throw const ByocException(ByocFailure.unknown, timedOut: true);
      await controller.confirmCreate(confirmed: true);
      await pumpSetup(tester, controller);
      final delete = find.text('Delete server');
      await tester.ensureVisible(delete);
      await tester.tap(delete);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(fixture.cloud.deletes, 0);
      await tester.tap(delete);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(fixture.cloud.deletes, 1);
      expect(
        find.text('The server and its firewall have been deleted.'),
        findsOneWidget,
      );
    },
  );

  for (final width in [360.0, 800.0, 1440.0]) {
    for (final scale in [1.0, 2.0]) {
      for (final brightness in Brightness.values) {
        for (final rtl in [false, true]) {
          testWidgets('layout $width scale=$scale $brightness RTL=$rtl', (
            tester,
          ) async {
            final fixture = SetupFixture();
            final controller = fixture.controller();
            addTearDown(controller.dispose);
            final semantics = tester.ensureSemantics();
            final name = '$width-${brightness.name}-rtl$rtl-scale$scale';
            Future<void> check(String step) async {
              expect(tester.takeException(), isNull, reason: step);
              await expectLater(
                tester,
                meetsGuideline(const OpenRailTouchTargetGuideline()),
              );
              // The body viewport must stay below the header even when its
              // child text is scrolled partly out of view.
              final header = tester.getRect(find.byType(AppBar));
              final body = tester.getRect(
                find.byType(SingleChildScrollView).first,
              );
              expect(body.top, greaterThanOrEqualTo(header.bottom));
              expect(find.byType(SettingsScaffold), findsOneWidget);
              await capture(tester, '$step-$name');
            }

            controller.busy = true;
            await pumpSetup(
              tester,
              controller,
              width: width,
              scale: scale,
              brightness: brightness,
              locale: Locale(rtl ? 'ar' : 'en'),
              reducedMotion: scale == 2,
              accent: brightness == Brightness.light ? 5 : 6,
            );
            await check('loading');
            controller.busy = false;
            await controller.initialize();
            await tester.pumpAndSettle();
            expect(
              Directionality.of(tester.element(find.byType(ByocSetupScreen))),
              rtl ? TextDirection.rtl : TextDirection.ltr,
            );
            await check('choose');
            controller.choose(CloudChoice.hetzner);
            await tester.pumpAndSettle();
            await check('token');
            await enterToken(tester);
            expect(fixture.cloud.serverCreates, 0);
            await check('plan');
            final confirm = find.byKey(const ValueKey('byoc-confirm-create'));
            await Scrollable.ensureVisible(
              tester.element(confirm),
              alignment: 1,
            );
            // Show the full bottom section. ensureVisible alone can leave a
            // region chip cut in half at the top of the viewport; that clipped
            // semantics rectangle is not the chip's actual hit target.
            final scroll = tester.state<ScrollableState>(
              find.byType(Scrollable).first,
            );
            scroll.position.jumpTo(scroll.position.maxScrollExtent);
            await tester.pumpAndSettle();
            expect(tester.getRect(confirm).height, greaterThanOrEqualTo(44));
            await check('plan-scrolled');
            fixture.cloud.boot = () async =>
                throw const ByocException(ByocFailure.unknown, timedOut: true);
            await controller.confirmCreate(confirmed: true);
            await tester.pumpAndSettle();
            expect(controller.stage, SetupStage.create);
            await check('create');
            final l = AppLocalizations.of(
              tester.element(find.byType(ByocSetupScreen)),
            )!;
            final delete = find.text(l.byocDeleteServer);
            await tester.ensureVisible(delete);
            await tester.pumpAndSettle();
            await tester.tap(delete);
            await tester.pumpAndSettle();
            expect(find.text(l.byocDeleteConfirm), findsOneWidget);
            expect(tester.takeException(), isNull);
            await expectLater(
              tester,
              meetsGuideline(const OpenRailTouchTargetGuideline()),
            );
            await capture(tester, 'delete-dialog-$name');
            await tester.tap(find.text(l.cancel));
            await tester.pumpAndSettle();
            expect(fixture.cloud.deletes, 0);
            fixture.cloud.boot = null;
            await controller.resume();
            await tester.pumpAndSettle();
            expect(controller.stage, SetupStage.done);
            await check('done');
            expect(find.byKey(const ValueKey('byoc-pair')), findsNothing);
            await controller.cancel(confirmed: true);
            await tester.pumpAndSettle();
            expect(controller.stage, SetupStage.cancelled);
            await check('cancelled');
            semantics.dispose();
          });
        }
      }
    }
  }

  for (final width in [360.0, 1440.0]) {
    testWidgets('long cloud labels and 30 sizes remain usable at $width', (
      tester,
    ) async {
      final fixture = SetupFixture();
      const suffix = 'representative-long-cloud-size-name';
      fixture.cloud.regionName =
          'Falkenstein / Germany / representative long region name';
      fixture.cloud.catalog = List.generate(
        30,
        (index) => CloudServerType(
          id: 'server-$index-$suffix',
          cores: index + 1,
          memoryGb: 4,
          architecture: 'x86',
          prices: [
            CloudPrice(
              hourly: '0.01',
              monthly: '${index + 5}.00',
              currency: 'EUR',
            ),
          ],
          locations: ['fsn1'],
        ),
      );
      final controller = fixture.controller();
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('token', remember: false);
      await chooseFixtureModel(controller);
      await pumpSetup(tester, controller, width: width, scale: 2);
      final lastSize = find.byKey(
        const ValueKey('byoc-size-fsn1-server-29-$suffix'),
      );
      await tester.scrollUntilVisible(
        lastSize,
        500,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(lastSize);
      await tester.pumpAndSettle();
      expect(controller.selected!.size, 'server-29-$suffix');
      expect(controller.selected!.monthly, 34);
      expect(find.textContaining('34.00'), findsWidgets);
      expect(fixture.cloud.serverCreates, 0);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('own server reuses the full manual SAS pairing screen', (
    tester,
  ) async {
    final controller = SetupFixture().controller();
    addTearDown(controller.dispose);
    await pumpSetup(tester, controller);
    await tester.tap(find.text('I have a server'));
    await tester.pumpAndSettle();
    expect(find.text('Pair this device'), findsNothing);
    expect(find.byType(PairingScreen), findsOneWidget);
  });

  testWidgets('keyboard can reach and activate a choice', (tester) async {
    final controller = SetupFixture().controller();
    addTearDown(controller.dispose);
    await pumpSetup(tester, controller);
    final choice = find.byKey(const ValueKey('byoc-choose-existing'));
    // Reach the approved existing-server card through normal tab traversal.
    for (var i = 0; i < 8; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final focused = FocusManager.instance.primaryFocus?.context;
      if (focused != null &&
          find
              .ancestor(
                of: find.byElementPredicate((e) => e == focused),
                matching: choice,
              )
              .evaluate()
              .isNotEmpty) {
        break;
      }
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(choice, findsNothing);
    expect(find.byType(PairingScreen), findsOneWidget);
    expect(controller.stage, SetupStage.choose);
  });
}

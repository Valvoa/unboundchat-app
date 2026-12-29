// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/shared/providers/connectivity_monitor.dart';
import 'package:unboundchat/services/sync/supabase_connectivity_service.dart';
import 'package:unboundchat/shared/widgets/network_status_banner.dart';

import '../../helpers/design_golden_harness.dart';

const _capture = bool.fromEnvironment('CAPTURE_OFFLINE_BANNER');
const _captureName = String.fromEnvironment(
  'OFFLINE_CAPTURE_NAME',
  defaultValue: 'after',
);
const _boundary = ValueKey('offline-banner-capture');
final _status = NotifierProvider<_Status, NetworkStatus>(_Status.new);

class _Status extends Notifier<NetworkStatus> {
  @override
  NetworkStatus build() => NetworkStatus.online;
  void change(NetworkStatus next) => state = next;
}

class _BackendHealth extends Fake implements SupabaseConnectivityService {
  @override
  int get consecutiveFailures => 0;
}

void main() {
  if (_capture) setUpAll(loadDesignGoldenFonts);

  testWidgets(
    'real offline banner stays hidden during rolling traffic then returns',
    (tester) async {
      final container = ProviderContainer(
        overrides: [
          platformConnectivityStreamProvider.overrideWith(
            (_) => const Stream.empty(),
          ),
          connectivityCheckProvider.overrideWithValue(
            () async => NetworkStatus.offline,
          ),
          supabaseConnectivityProvider.overrideWithValue(_BackendHealth()),
        ],
      );
      await _pump(
        tester,
        container,
        home: Consumer(
          builder: (context, ref, _) => Scaffold(
            appBar: AppBar(
              title: HermesChatHeader(
                title: 'Synthetic agent',
                connected: true,
                networkOffline:
                    ref.watch(networkStatusProvider) == NetworkStatus.offline,
              ),
            ),
          ),
        ),
      );
      final context = tester.element(find.byType(NetworkAwareWidget));
      final l10n = AppLocalizations.of(context)!;
      final label = l10n.youreOffline;
      expect(find.text(label), findsOneWidget);
      expect(find.text(l10n.connected), findsNothing);
      ConnectivityMonitor.reportTrafficSuccess();
      await tester.pumpAndSettle();
      expect(find.text(label), findsNothing);
      expect(find.text(l10n.connected), findsOneWidget);
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 10));
        await tester.pumpAndSettle();
        expect(find.text(label), findsNothing);
        expect(find.text(l10n.connected), findsOneWidget);
        ConnectivityMonitor.reportTrafficSuccess();
        container
            .read(connectivityMonitorProvider)
            .observe(NetworkStatus.offline);
        await tester.pumpAndSettle();
        expect(find.text(label), findsNothing);
        expect(find.text(l10n.connected), findsOneWidget);
      }
      await tester.pump(ConnectivityMonitor.trafficValidity);
      await tester.pumpAndSettle();
      expect(find.text(label), findsOneWidget);
      expect(find.text(l10n.connected), findsNothing);
      await tester.pumpWidget(const SizedBox());
      container.dispose();
      await tester.pump();
    },
  );

  for (final variant in [
    (
      name: 'mobile-light',
      size: const Size(411, 892),
      brightness: Brightness.light,
      locale: const Locale('en'),
      scale: 1.0,
      inset: const EdgeInsets.only(top: 32, bottom: 20),
    ),
    (
      name: 'narrow-dark-large',
      size: const Size(360, 800),
      brightness: Brightness.dark,
      locale: const Locale('de'),
      scale: 3.0,
      inset: const EdgeInsets.fromLTRB(18, 32, 10, 20),
    ),
    (
      name: 'rtl-dark-large',
      size: const Size(360, 800),
      brightness: Brightness.dark,
      locale: const Locale('ar'),
      scale: 3.0,
      inset: const EdgeInsets.only(top: 32, bottom: 20),
    ),
    (
      name: 'desktop',
      size: const Size(1280, 800),
      brightness: Brightness.light,
      locale: const Locale('en'),
      scale: 1.0,
      inset: EdgeInsets.zero,
    ),
  ]) {
    testWidgets(
      '${variant.name}: offline strip respects safe area and themed text',
      (tester) async {
        final semantics = tester.ensureSemantics();
        try {
          final container = ProviderContainer(
            overrides: [
              networkStatusProvider.overrideWith((ref) => ref.watch(_status)),
            ],
          );
          addTearDown(container.dispose);
          container.read(_status.notifier).change(NetworkStatus.offline);
          await _pump(
            tester,
            container,
            size: variant.size,
            brightness: variant.brightness,
            locale: variant.locale,
            scale: variant.scale,
            inset: variant.inset,
          );
          final context = tester.element(find.byType(NetworkAwareWidget));
          final label = AppLocalizations.of(context)!.youreOffline;
          final bannerText = find.text(label);
          final rect = tester.getRect(bannerText);
          final paragraph = tester.renderObject<RenderParagraph>(bannerText);
          if (_capture) {
            await _saveCapture(tester, '${variant.name}-$_captureName');
          }
          expect(tester.takeException(), isNull);
          expect(rect.top, greaterThanOrEqualTo(variant.inset.top));
          final strip = tester.getRect(
            find
                .ancestor(of: bannerText, matching: find.byType(Material))
                .first,
          );
          expect(strip.top, variant.inset.top);
          expect(tester.getTopLeft(find.byType(AppBar)).dy, strip.bottom);
          expect(rect.left, greaterThanOrEqualTo(variant.inset.left));
          expect(
            rect.right,
            lessThanOrEqualTo(variant.size.width - variant.inset.right),
          );
          expect(
            paragraph.text.style!.decoration,
            isNot(TextDecoration.underline),
          );
          expect(
            paragraph.text.style!.decorationStyle,
            isNot(TextDecorationStyle.double),
          );
          expect(
            tester.getSize(find.byType(AppBar)).height,
            _toolbarHeight(tester),
          );
          final page = tester.state<_PageState>(find.byType(_Page));
          expect(MediaQuery.paddingOf(page.context).top, 0);
          expect(
            MediaQuery.paddingOf(page.context).bottom,
            variant.inset.bottom,
          );
          expect(find.bySemanticsLabel(label), findsOneWidget);
        } finally {
          semantics.dispose();
        }
      },
    );
  }

  testWidgets(
    'connectivity changes retain navigator, route, text and keyboard focus',
    (tester) async {
      final container = ProviderContainer(
        overrides: [
          networkStatusProvider.overrideWith((ref) => ref.watch(_status)),
        ],
      );
      addTearDown(container.dispose);
      await _pump(tester, container);
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      unawaited(
        navigator.push(MaterialPageRoute<void>(builder: (_) => const _Page())),
      );
      await tester.pumpAndSettle();
      final page = tester.state<_PageState>(find.byType(_Page).last);
      await tester.enterText(find.byType(TextField).last, 'Synthetic draft');
      page.focus.requestFocus();
      await tester.pump();
      expect(page.focus.hasFocus, isTrue);
      for (final status in [
        NetworkStatus.offline,
        NetworkStatus.unknown,
        NetworkStatus.offline,
        NetworkStatus.online,
      ]) {
        container.read(_status.notifier).change(status);
        await tester.pumpAndSettle();
        expect(
          tester.state<NavigatorState>(find.byType(Navigator)),
          same(navigator),
        );
        expect(tester.state<_PageState>(find.byType(_Page).last), same(page));
        expect(navigator.canPop(), isTrue);
        expect(page.controller.text, 'Synthetic draft');
        expect(page.focus.hasFocus, isTrue);
        expect(
          MediaQuery.paddingOf(page.context).top,
          status == NetworkStatus.offline ? 0 : 32,
        );
        expect(
          tester.getSize(find.byType(AppBar).last).height,
          _toolbarHeight(tester) + (status == NetworkStatus.offline ? 0 : 32),
        );
        expect(tester.takeException(), isNull);
      }
    },
  );
}

Future<void> _pump(
  WidgetTester tester,
  ProviderContainer container, {
  Widget home = const _Page(),
  Size size = const Size(411, 892),
  Brightness brightness = Brightness.light,
  Locale locale = const Locale('en'),
  double scale = 1,
  EdgeInsets inset = const EdgeInsets.only(top: 32, bottom: 20),
}) async {
  PlatformUI.debugIsDesktopOverride = size.width >= 800;
  addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: brightness == Brightness.dark ? AppTheme.dark : AppTheme.light,
        locale: locale,
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            padding: inset,
            viewPadding: inset,
            textScaler: TextScaler.linear(scale),
            disableAnimations: true,
          ),
          child: RepaintBoundary(
            key: _boundary,
            child: AppCanvas(child: NetworkAwareWidget(child: child!)),
          ),
        ),
        home: home,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

class _Page extends StatefulWidget {
  const _Page();
  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  final controller = TextEditingController();
  final focus = FocusNode();
  @override
  void dispose() {
    controller.dispose();
    focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text(
        'Synthetic chat',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    ),
    body: SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: TextField(controller: controller, focusNode: focus),
      ),
    ),
  );
}

Future<void> _saveCapture(WidgetTester tester, String name) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_boundary),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      final file = File('build/offline-banner/$name.png');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(data!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

double _toolbarHeight(WidgetTester tester) {
  final finder = find.byType(AppBar).last;
  return AppBar.preferredHeightFor(
    tester.element(finder),
    tester.widget<AppBar>(finder).preferredSize,
  );
}

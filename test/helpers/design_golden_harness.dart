// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

enum DesignGoldenFormFactor {
  mobile,
  desktop;

  bool get isDesktop => this == DesignGoldenFormFactor.desktop;

  Size get logicalSize => switch (this) {
    DesignGoldenFormFactor.mobile => const Size(412, 892),
    DesignGoldenFormFactor.desktop => const Size(1280, 800),
  };
}

Future<void>? _designGoldenFonts;
bool _designGoldenFontsLoaded = false;

/// Canonical Phase 5 font loader. Exact-pixel baselines are authored on Linux.
Future<void> loadDesignGoldenFonts() async {
  // A completed future from setUpAll belongs to its real async zone. Widget
  // tests need a fresh completion in their fake async zone when fonts are ready.
  if (_designGoldenFontsLoaded) return;
  await (_designGoldenFonts ??= _loadDesignGoldenFonts());
  _designGoldenFontsLoaded = true;
}

// FontLoader registers fonts in the engine for the isolate's lifetime. Loading
// them for every matrix case retains duplicate native font data and grows the
// heap before coverage collection. Share pending loads as well as finished ones.
Future<void> _loadDesignGoldenFonts() async {
  final families = <String, List<String>>{
    'Inter': [
      'assets/fonts/Inter-Light.ttf',
      'assets/fonts/Inter-Regular.ttf',
      'assets/fonts/Inter-Medium.ttf',
      'assets/fonts/Inter-SemiBold.ttf',
      'assets/fonts/Inter-Bold.ttf',
      'assets/fonts/Inter-ExtraBold.ttf',
    ],
    'NotoColorEmoji': ['assets/fonts/Noto-COLRv1.ttf'],
    'InstrumentSerif': ['assets/fonts/InstrumentSerif-Regular.ttf'],
    'JetBrainsMono': [
      'assets/fonts/JetBrainsMono-Regular.ttf',
      'assets/fonts/JetBrainsMono-Medium.ttf',
    ],
    'MaterialIcons': ['fonts/MaterialIcons-Regular.otf'],
    'packages/lucide_icons/Lucide': ['packages/lucide_icons/assets/lucide.ttf'],
    'packages/phosphor_flutter/PhosphorBold': [
      'packages/phosphor_flutter/lib/fonts/Phosphor-Bold.ttf',
    ],
    'packages/phosphor_flutter/PhosphorDuotone': [
      'packages/phosphor_flutter/lib/fonts/Phosphor-Duotone.ttf',
    ],
    'packages/phosphor_flutter/PhosphorFill': [
      'packages/phosphor_flutter/lib/fonts/Phosphor-Fill.ttf',
    ],
    'packages/phosphor_flutter/PhosphorLight': [
      'packages/phosphor_flutter/lib/fonts/Phosphor-Light.ttf',
    ],
    'packages/phosphor_flutter/PhosphorRegular': [
      'packages/phosphor_flutter/lib/fonts/Phosphor.ttf',
    ],
    'packages/phosphor_flutter/PhosphorThin': [
      'packages/phosphor_flutter/lib/fonts/Phosphor-Thin.ttf',
    ],
  };

  for (final entry in families.entries) {
    final loader = FontLoader(entry.key);
    for (final asset in entry.value) {
      loader.addFont(rootBundle.load(asset));
    }
    await loader.load();
  }
}

void prepareDesignGoldenViewport(
  WidgetTester tester,
  DesignGoldenFormFactor formFactor,
) {
  const devicePixelRatio = 2.0;
  tester.view.physicalSize = formFactor.logicalSize * devicePixelRatio;
  tester.view.devicePixelRatio = devicePixelRatio;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Future<void> pumpDesignGolden(
  WidgetTester tester, {
  required Widget home,
  required Brightness brightness,
  required DesignGoldenFormFactor formFactor,
  List<Override> overrides = const [],
  bool tickerModeEnabled = false,
  Locale locale = const Locale('en'),
  double textScale = 1,
  Duration? Function(int, Object)? retry,
}) async {
  PlatformUI.debugIsDesktopOverride = formFactor.isDesktop;
  addTearDown(() => PlatformUI.debugIsDesktopOverride = null);

  await tester.pumpWidget(
    ProviderScope(
      overrides: overrides,
      retry: retry,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        locale: locale,
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: true,
            textScaler: TextScaler.linear(textScale),
          ),
          child: TickerMode(enabled: tickerModeEnabled, child: child!),
        ),
        home: home,
      ),
    ),
  );
  // Asset images and Riverpod Stream.value overrides both resolve through
  // microtasks. A few bounded frames keep first-test goldens identical to
  // subsequent cached runs without waiting on animations or periodic timers.
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 1));
  }
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });
}

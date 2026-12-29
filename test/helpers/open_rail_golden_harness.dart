// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import 'design_golden_harness.dart';

bool _arabicFontLoaded = false;

Future<void> _loadArabicGoldenFont() async {
  if (_arabicFontLoaded) return;
  // The test engine does not inherit the host OS's Arabic font fallback.
  final bytes = File('test/fonts/NotoSansArabic-Regular.ttf').readAsBytesSync();
  final loader = FontLoader('Noto Sans Arabic')
    ..addFont(Future.value(ByteData.sublistView(bytes)));
  await loader.load();
  _arabicFontLoaded = true;
}

/// Physical sizes for the Open Rail visual checks.
enum OpenRailFormFactor {
  phone(Size(412, 892), false),
  phoneCompact(Size(393, 852), false),
  foldableClosed(Size(344, 882), false),
  foldable(Size(884, 1104), false),
  tablet(Size(820, 1180), false),
  tabletLandscape(Size(1180, 820), false),
  desktop(Size(1440, 900), true),
  desktopCompact(Size(1280, 800), true),
  desktopHalf(Size(720, 900), true);

  const OpenRailFormFactor(this.logicalSize, this.isDesktop);

  final Size logicalSize;
  final bool isDesktop;
}

/// Pumps an isolated Open Rail surface without changing older golden sizes.
Future<void> pumpOpenRailGolden(
  WidgetTester tester, {
  required Widget home,
  required Brightness brightness,
  OpenRailFormFactor formFactor = OpenRailFormFactor.phone,
  Color accent = AccentPresets.defaultSeed,
  TextDirection textDirection = TextDirection.ltr,
  bool reduceMotion = true,
  double textScale = 1,
  Locale? locale,
  List<Override> overrides = const [],
}) async {
  await loadDesignGoldenFonts();
  if (locale?.languageCode == 'ar' || textDirection == TextDirection.rtl) {
    await _loadArabicGoldenFont();
  }
  PlatformUI.debugIsDesktopOverride = formFactor.isDesktop;
  AppLayoutClass.debugOverride = formFactor.isDesktop
      ? AppLayoutClass.desktop
      : formFactor == OpenRailFormFactor.phone ||
            formFactor == OpenRailFormFactor.phoneCompact ||
            formFactor == OpenRailFormFactor.foldableClosed
      ? AppLayoutClass.phone
      : AppLayoutClass.splitTouch;
  final theme = AppTheme.fromSeed(accent, brightness);
  tester.view.physicalSize = formFactor.logicalSize;
  tester.view.devicePixelRatio = 1;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    PlatformUI.debugIsDesktopOverride = null;
    AppLayoutClass.debugOverride = null;
  });
  await tester.pumpWidget(
    ProviderScope(
      overrides: overrides,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        locale:
            locale ??
            (textDirection == TextDirection.rtl
                ? const Locale('ar')
                : const Locale('en')),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        theme: theme.copyWith(
          textTheme: theme.textTheme.apply(
            fontFamilyFallback: const ['NotoColorEmoji', 'Noto Sans Arabic'],
          ),
          primaryTextTheme: theme.primaryTextTheme.apply(
            fontFamilyFallback: const ['NotoColorEmoji', 'Noto Sans Arabic'],
          ),
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: reduceMotion,
            textScaler: TextScaler.linear(textScale),
          ),
          child: Directionality(textDirection: textDirection, child: child!),
        ),
        home: home,
      ),
    ),
  );
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 1));
  }
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });
}

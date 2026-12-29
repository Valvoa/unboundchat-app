// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

/// [createTestApp] with reduced motion on, so the ambient Open Rail loops
/// (the alive logo in empty states) settle and `pumpAndSettle` returns.
Widget createReducedMotionTestApp({
  required Widget child,
  required List<Override> overrides,
  Locale locale = const Locale('en'),
  ThemeData? theme,
  double textScale = 1,
}) {
  return ProviderScope(
    overrides: overrides,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: theme ?? AppTheme.light,
      builder: (context, app) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations: true,
          textScaler: TextScaler.linear(textScale),
        ),
        child: app!,
      ),
      home: child,
    ),
  );
}

// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../core/config/locale_provider.dart';
import '../../core/config/spacing.dart';
import '../../core/config/theme.dart';
import '../../core/config/theme_provider.dart';

/// A readable exit path when Linux cannot open its desktop keyring at startup.
/// No account, database, or chat providers are constructed by this screen.
class StartupStorageUnavailableApp extends ConsumerWidget {
  const StartupStorageUnavailableApp({super.key, required this.onClose});

  final VoidCallback onClose;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(themeSettingsProvider);
    return MaterialApp(
      title: 'UnboundChat',
      debugShowCheckedModeBanner: false,
      locale: ref.watch(localeProvider),
      localeListResolutionCallback: AppLocales.resolvePreferredLocales,
      supportedLocales: AppLocales.supportedLocales,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      theme: settings.seedColor == null
          ? AppTheme.buildLight()
          : AppTheme.fromSeed(settings.seedColor!, Brightness.light),
      darkTheme: settings.seedColor == null
          ? AppTheme.buildDark()
          : AppTheme.fromSeed(settings.seedColor!, Brightness.dark),
      themeMode: settings.themeMode,
      home: Builder(
        builder: (context) {
          final l10n = AppLocalizations.of(context)!;
          final text = Theme.of(context).textTheme;
          return Scaffold(
            body: SafeArea(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(AppSpacing.xl),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 480),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Semantics(
                          header: true,
                          liveRegion: true,
                          child: Text(
                            l10n.startupStorageUnavailableTitle,
                            style: text.headlineSmall,
                          ),
                        ),
                        const SizedBox(height: AppSpacing.l),
                        Text(
                          l10n.startupStorageUnavailableBody,
                          style: text.bodyLarge,
                        ),
                        const SizedBox(height: AppSpacing.xl),
                        SizedBox(
                          height: kMinInteractiveDimension,
                          child: FilledButton(
                            autofocus: true,
                            onPressed: onClose,
                            child: Text(l10n.close),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

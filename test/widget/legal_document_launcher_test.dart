// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/utils/legal_document_launcher.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';

import '../helpers/test_app.dart';
import '../helpers/test_provider_overrides.dart';

class _LegalLauncher extends UrlLauncherPlatform {
  _LegalLauncher(this.response);
  final Future<bool> Function() response;
  final urls = <String>[];
  final modes = <PreferredLaunchMode>[];
  @override
  Null get linkDelegate => null;
  @override
  Future<bool> launchUrl(String url, LaunchOptions options) {
    urls.add(url);
    modes.add(options.mode);
    return response();
  }
}

void main() {
  late UrlLauncherPlatform previous;
  setUp(() => previous = UrlLauncherPlatform.instance);
  tearDown(() => UrlLauncherPlatform.instance = previous);

  Future<void> mount(WidgetTester tester, LegalDocument document) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => openLegalDocument(context, document),
                child: const Text('Open legal document'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open legal document'));
    await tester.pump();
  }

  for (final document in LegalDocument.values) {
    testWidgets('opens only the published ${document.name} URI externally', (
      tester,
    ) async {
      final launcher = _LegalLauncher(() async => true);
      UrlLauncherPlatform.instance = launcher;
      await mount(tester, document);
      expect(launcher.urls, [document.url]);
      expect(launcher.modes, [PreferredLaunchMode.externalApplication]);
      expect(find.byType(MaterialBanner), findsNothing);
    });
  }

  for (final document in LegalDocument.values) {
    for (final surface in ['onboarding', 'settings']) {
      testWidgets(
        '$surface ${document.name} control uses the shared external launcher',
        (tester) async {
          await initTestPreferences(values: {'app_locale': 'en'});
          final fixtures = createTestOverrides(onboardingCompleted: false);
          addTearDown(fixtures.db.close);
          final launcher = _LegalLauncher(() async => true);
          UrlLauncherPlatform.instance = launcher;
          await tester.pumpWidget(
            createTestApp(
              overrides: fixtures.overrides,
              child: Builder(
                builder: (context) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(disableAnimations: true),
                  child: surface == 'onboarding'
                      ? OnboardingScreen(
                          onComplete: () {},
                          debugServerFreeTierEnabled: true,
                        )
                      : Scaffold(
                          body: Column(
                            children: aboutSectionTiles().sublist(1, 3),
                          ),
                        ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          if (surface == 'onboarding') {
            await tester.tap(find.text('Continue'));
            await tester.pumpAndSettle();
          }
          final l10n = AppLocalizations.of(
            tester.element(find.byType(Scaffold).first),
          )!;
          final label = document == LegalDocument.terms
              ? l10n.termsOfService
              : l10n.privacyPolicy;
          await tester.ensureVisible(find.text(label));
          await tester.tap(find.text(label));
          await tester.pump();
          expect(launcher.urls, [document.url]);
          expect(launcher.modes, [PreferredLaunchMode.externalApplication]);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        },
      );
    }
  }

  testWidgets(
    'missing browser exposes actual legal URL and truthful copy action',
    (tester) async {
      final launcher = _LegalLauncher(() async => false);
      UrlLauncherPlatform.instance = launcher;
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await mount(tester, LegalDocument.privacy);
      await tester.pump();
      final context = tester.element(find.byType(Scaffold));
      final l10n = AppLocalizations.of(context)!;
      expect(
        find.text(
          l10n.legalDocumentBrowserUnavailable(AppConfig.privacyPolicyUrl),
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.copy));
      await tester.pump();
      expect(copied, AppConfig.privacyPolicyUrl);
      expect(find.text(l10n.copiedToClipboard), findsOneWidget);
      expect(launcher.urls, [AppConfig.privacyPolicyUrl]);
    },
  );

  for (final code in ['open_error', 'channel-error']) {
    testWidgets('platform $code is actionable without rendering raw error', (
      tester,
    ) async {
      final launcher = _LegalLauncher(
        () async => throw PlatformException(
          code: code,
          message: 'sensitive-callback-canary: ShellExecute error code 5',
        ),
      );
      UrlLauncherPlatform.instance = launcher;
      await mount(tester, LegalDocument.terms);
      await tester.pump();
      final l10n = AppLocalizations.of(tester.element(find.byType(Scaffold)))!;
      expect(
        find.text(l10n.legalDocumentOpenFailed(AppConfig.termsOfServiceUrl)),
        findsOneWidget,
      );
      expect(find.textContaining('sensitive-callback-canary'), findsNothing);
      expect(launcher.urls, [AppConfig.termsOfServiceUrl]);
    });
  }

  testWidgets('timeout offers unconfirmed outcome and observes late error', (
    tester,
  ) async {
    final response = Completer<bool>();
    final launcher = _LegalLauncher(() => response.future);
    UrlLauncherPlatform.instance = launcher;
    await mount(tester, LegalDocument.terms);
    await tester.pump(InteractionBudgets.network);
    await tester.pump();
    final l10n = AppLocalizations.of(tester.element(find.byType(Scaffold)))!;
    expect(
      find.text(l10n.legalDocumentOpenUnconfirmed(AppConfig.termsOfServiceUrl)),
      findsOneWidget,
    );
    response.completeError(
      PlatformException(code: 'open_error', message: 'late-canary'),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(launcher.urls, [AppConfig.termsOfServiceUrl]);
  });

  testWidgets('retired context receives no late legal feedback', (
    tester,
  ) async {
    final response = Completer<bool>();
    final launcher = _LegalLauncher(() => response.future);
    UrlLauncherPlatform.instance = launcher;
    await mount(tester, LegalDocument.terms);
    await tester.pumpWidget(const SizedBox.shrink());
    response.complete(false);
    await tester.pump();
    expect(find.byType(MaterialBanner), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../helpers/catalog_key_rejection_fixtures.dart';
import '../../helpers/test_app.dart';

final _l10n = AppLocalizationsEn();

final _endpoints = StateProvider<List<SelfHostedEndpoint>>(
  (_) => [
    SelfHostedEndpoint(
      id: 'synthetic',
      name: 'Synthetic local server',
      baseUrl: 'http://localhost:1234/v1',
      createdAt: DateTime(2026),
    ),
  ],
);

Future<ProviderContainer> _pumpPicker(
  WidgetTester tester, {
  required CatalogTransport transport,
  Set<ApiProvider> keys = const {},
  bool freeTier = false,
  List<Override> extra = const [],
  double textScale = 1,
}) async {
  final setup = keyRejectedOverrides(
    transport: transport,
    keys: keys,
    freeTier: freeTier,
    extra: extra,
  );
  addTearDown(setup.db.close);
  await tester.pumpWidget(
    createTestApp(
      overrides: setup.overrides,
      child: MediaQuery(
        data: MediaQueryData(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: true,
        ),
        child: const ModelSelectionScreen(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return ProviderScope.containerOf(
    tester.element(find.byType(ModelSelectionScreen)),
  );
}

/// Disposes the container so its catalog retry timer cannot outlive the test.
Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

void _expectNoKeyClaim() {
  for (final provider in ApiProvider.values) {
    expect(
      find.text(_l10n.apiKeyRejectedByProvider(provider.displayName)),
      findsNothing,
    );
  }
  expect(find.text(_l10n.apiKeyRejected), findsNothing);
}

void main() {
  setUp(() {
    PlatformUI.debugIsDesktopOverride = false;
    AppConfig.debugApplePureByokOverride = false;
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    AppConfig.debugApplePureByokOverride = null;
  });

  for (final provider in ApiProvider.values) {
    testWidgets(
      'a rejected ${provider.displayName} key is named, opens its own setup '
      'and stops automatic retries',
      (tester) async {
        final logs = captureLogLines();
        final transport = CatalogTransport((_) => keyRejected401);
        await _pumpPicker(tester, transport: transport, keys: {provider});
        final message = _l10n.apiKeyRejectedByProvider(provider.displayName);

        expect(find.text(message), findsOneWidget);
        expect(find.text(_l10n.couldNotLoadThisSection), findsNothing);
        expect(
          find.widgetWithText(FilledButton, _l10n.setUpApiKey),
          findsOneWidget,
        );
        expect(find.widgetWithText(TextButton, _l10n.retry), findsOneWidget);

        final semantics = tester.ensureSemantics();
        expect(
          tester.getSemantics(find.text(message)),
          isSemantics(label: message, isLiveRegion: true),
        );
        expect(
          tester.getSemantics(
            find.widgetWithText(FilledButton, _l10n.setUpApiKey),
          ),
          isSemantics(label: _l10n.setUpApiKey, isButton: true),
        );
        semantics.dispose();

        // A rejected key cannot recover on its own: no background retries.
        final requests = transport.total;
        await tester.pump(const Duration(minutes: 10));
        await tester.pumpAndSettle();
        expect(transport.total, requests);

        await tester.tap(find.text(_l10n.setUpApiKey));
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<ApiKeySetupScreen>(find.byType(ApiKeySetupScreen))
              .provider,
          provider,
        );
        expect(logs.join('\n'), isNot(contains(keySentinel)));
        await _unmount(tester);
      },
    );
  }

  testWidgets(
    'a free-service 401 says the app could not be verified, never "your key"',
    (tester) async {
      final transport = CatalogTransport((_) => keyRejected401);
      await _pumpPicker(tester, transport: transport, freeTier: true);

      expect(find.text(_l10n.freeTierAppVerificationError), findsOneWidget);
      _expectNoKeyClaim();
      expect(find.widgetWithText(FilledButton, _l10n.retry), findsOneWidget);
      expect(
        find.widgetWithText(TextButton, _l10n.setUpApiKey),
        findsOneWidget,
      );
      final semantics = tester.ensureSemantics();
      expect(
        tester.getSemantics(find.text(_l10n.freeTierAppVerificationError)),
        isSemantics(isLiveRegion: true),
      );
      semantics.dispose();
      await _unmount(tester);
    },
  );

  for (final provider in [ApiProvider.openRouter, ApiProvider.google]) {
    testWidgets(
      'an HTML 403 block page from ${provider.displayName} is not called a '
      'key rejection and keeps retrying; a 401 is',
      (tester) async {
        final transport = CatalogTransport((_) => htmlBlockPage403);
        await _pumpPicker(tester, transport: transport, keys: {provider});

        expect(find.text(_l10n.couldNotLoadThisSection), findsOneWidget);
        _expectNoKeyClaim();
        final requests = transport.total;
        await tester.pump(const Duration(seconds: 6));
        await tester.pumpAndSettle();
        expect(transport.total, greaterThan(requests));

        transport.reply = (_) => keyRejected401;
        await tester.tap(find.text(_l10n.retry));
        await tester.pumpAndSettle();
        expect(
          find.text(_l10n.apiKeyRejectedByProvider(provider.displayName)),
          findsOneWidget,
        );
        await _unmount(tester);
      },
    );
  }

  testWidgets(
    'a rejected key plus a network failure names the key and keeps retrying',
    (tester) async {
      final transport = CatalogTransport(
        (route) => route == CatalogRoute.openAi ? null : keyRejected401,
      );
      await _pumpPicker(
        tester,
        transport: transport,
        keys: {ApiProvider.openRouter, ApiProvider.openAi},
      );

      expect(find.text(_l10n.apiKeyRejectedByProvider('OpenRouter')), findsOne);
      expect(find.widgetWithText(TextButton, _l10n.retry), findsOneWidget);
      final requests = transport.total;
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(transport.total, greaterThan(requests));
      await _unmount(tester);
    },
  );

  testWidgets('removing a local server keeps the rejected-key screen', (
    tester,
  ) async {
    final transport = CatalogTransport((_) => keyRejected401);
    final container = await _pumpPicker(
      tester,
      transport: transport,
      keys: {ApiProvider.openRouter},
      extra: [
        enabledSelfHostedEndpointsProvider.overrideWith(
          (ref) => ref.watch(_endpoints),
        ),
        selfHostedServiceProvider('synthetic').overrideWith((_) async => null),
      ],
    );
    final message = _l10n.apiKeyRejectedByProvider('OpenRouter');
    expect(find.text(message), findsOneWidget);

    container.read(_endpoints.notifier).state = const [];
    await tester.pumpAndSettle();
    expect(find.text(message), findsOneWidget);
    expect(find.text(_l10n.couldNotLoadThisSection), findsNothing);
    await _unmount(tester);
  });

  testWidgets('the rejected-key screen fits a phone at text scale 2.0', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final transport = CatalogTransport((_) => keyRejected401);
    await _pumpPicker(
      tester,
      transport: transport,
      keys: {ApiProvider.openRouter},
      textScale: 2,
    );

    expect(tester.takeException(), isNull);
    expect(find.text(_l10n.apiKeyRejectedByProvider('OpenRouter')), findsOne);
    final setUp = find.widgetWithText(FilledButton, _l10n.setUpApiKey);
    await tester.ensureVisible(setUp);
    expect(tester.getSize(setUp).height, greaterThanOrEqualTo(44));
    expect(tester.getSize(setUp).width, lessThanOrEqualTo(360));
    await tester.tap(setUp);
    await tester.pumpAndSettle();
    expect(find.byType(ApiKeySetupScreen), findsOneWidget);
    await _unmount(tester);
  });
}

// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/providers/ai_transfer_review_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/privacy/ai_transfer_review.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';

import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';

final class _Persistence implements AiTransferConsentPersistence {
  final values = <String, String>{};
  bool fail = false;
  Future<void>? holdWrite;
  final attemptedWrite = Completer<void>();
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    if (!attemptedWrite.isCompleted) attemptedWrite.complete();
    await holdWrite;
    if (fail) throw StateError('Synthetic storage unavailable');
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async => values.remove(key);
}

const _arabicFonts = String.fromEnvironment('AI_CONSENT_ARABIC_FONT_DIR');
const _captureUi = bool.fromEnvironment('AI_CONSENT_CAPTURE_UI');

void main() {
  setUpAll(() async {
    await loadDesignGoldenFonts();
    if (_arabicFonts.isNotEmpty) {
      final loader = FontLoader('ConsentCaptureArabic');
      for (final style in ['Regular', 'Bold']) {
        loader.addFont(
          File(
            '$_arabicFonts/NotoSansArabic-$style.ttf',
          ).readAsBytes().then(ByteData.sublistView),
        );
      }
      await loader.load();
    }
  });
  late _Persistence persistence;
  late AiTransferConsentService service;
  late AiTransferReviewPlan plan;
  late bool current;
  final route = AiTransferRoute(
    destination: 'openrouter',
    routingContext: 'synthetic-automatic-pdf',
    pdfEngine: 'mistral-ocr',
    automaticPdfOcr: true,
    recipients: [
      AiTransferRecipient(id: 'openrouter', name: 'OpenRouter'),
      AiTransferRecipient(id: 'mistral', name: 'Mistral AI'),
      for (var i = 0; i < 160; i++)
        AiTransferRecipient(
          id: 'openrouter:host-$i',
          name: 'Representative model hosting organization $i',
        ),
    ],
  );
  final scope = route.scope(AiTransferPurpose.chat, {
    AiTransferData.text,
    AiTransferData.history,
    AiTransferData.instructions,
    AiTransferData.document,
    AiTransferData.image,
  });
  setUp(() async {
    current = true;
    persistence = _Persistence();
    service = AiTransferConsentService(
      identity: LocalDataIdentity.authenticated('synthetic'),
      store: AiTransferConsentStore(persistence),
      identityIsCurrent: () => current,
    )..configure('apple-ai-sharing-v2');
    await service.savedScopes();
    final admission = AiTransferClientAdmission(
      service: service,
      authorityIsCurrent: () async => current,
    );
    plan = AiTransferReviewPlan([
      AiTransferReviewEntry(
        route,
        scope,
        admission,
        service.beginReview(scope),
      ),
    ], () => current);
  });

  Future<void> mount(
    WidgetTester tester, {
    void Function(bool?)? result,
    ThemeData? theme,
    Locale locale = const Locale('en'),
    double scale = 1,
  }) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        theme: locale.languageCode == 'ar' && _arabicFonts.isNotEmpty
            ? (theme ?? AppTheme.light).copyWith(
                textTheme: (theme ?? AppTheme.light).textTheme.apply(
                  fontFamily: 'ConsentCaptureArabic',
                  fontFamilyFallback: const ['Inter'],
                ),
              )
            : theme,
        locale: locale,
        child: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                final accepted = await showAppDialog<bool>(
                  context: context,
                  builder: (context) => MediaQuery(
                    data: MediaQuery.of(
                      context,
                    ).copyWith(textScaler: TextScaler.linear(scale)),
                    child: DefaultTextStyle.merge(
                      style: TextStyle(
                        fontFamilyFallback: _arabicFonts.isEmpty
                            ? null
                            : const ['ConsentCaptureArabic', 'Inter'],
                      ),
                      child: AiTransferReviewDialog(plan: plan),
                    ),
                  ),
                );
                result?.call(accepted);
              },
              child: const Text('Review'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
  }

  testWidgets('Not now saves nothing; Allow saves exactly the reviewed set', (
    tester,
  ) async {
    bool? accepted;
    var result = Completer<bool?>();
    await mount(
      tester,
      result: (value) {
        accepted = value;
        result.complete(value);
      },
    );
    expect(find.text('OpenRouter'), findsOneWidget);
    expect(find.text('Mistral AI'), findsOneWidget);
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    expect(accepted, isFalse);
    expect(await tester.runAsync(service.savedScopes), isEmpty);
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    result = Completer<bool?>();
    await tester.runAsync(() async {
      await tester.tap(find.text('Allow on this device'));
      await persistence.attemptedWrite.future;
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(
      accepted,
      isTrue,
      reason: tester
          .widgetList<Text>(find.byType(Text))
          .map((item) => item.data)
          .join('|'),
    );
    expect(
      (await tester.runAsync(service.savedScopes))!.single.fingerprint,
      scope.fingerprint,
    );
  });
  testWidgets(
    'stale review does not grant; indeterminate save stays in review',
    (tester) async {
      await mount(tester);
      current = false;
      await tester.tap(find.text('Allow on this device'));
      await tester.pumpAndSettle();
      expect(persistence.values, isEmpty);
      expect(find.byType(AiTransferReviewDialog), findsOneWidget);
      current = true;
      persistence.fail = true;
      await tester.runAsync(() async {
        await tester.tap(find.text('Allow on this device'));
        await persistence.attemptedWrite.future;
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pumpAndSettle();
      expect(find.byType(AiTransferReviewDialog), findsOneWidget);
      expect(find.textContaining('Couldn’t verify'), findsOneWidget);
    },
  );

  testWidgets('back and barrier dismissal cannot abandon pending approval', (
    tester,
  ) async {
    late Completer<void> release;
    await tester.runAsync(() async {
      release = Completer<void>();
      persistence.holdWrite = release.future;
    });
    bool? result;
    await mount(tester, result: (value) => result = value);
    await tester.runAsync(() async {
      await tester.tap(find.text('Allow on this device'));
      await persistence.attemptedWrite.future;
    });
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.tapAt(const Offset(5, 5));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(AiTransferReviewDialog), findsOneWidget);
    expect(result, isNull);
    current = false;
    await tester.runAsync(() async {
      release.complete();
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(result, isNull);
    expect(find.byType(AiTransferReviewDialog), findsOneWidget);
    expect(current, isFalse);
  });

  testWidgets(
    'conditional file routes explain alternatives without changing scope',
    (tester) async {
      final plain = AiTransferRoute(
        destination: 'openrouter',
        routingContext: 'synthetic-automatic-plain',
        recipients: route.recipients
            .where((recipient) => recipient.id != 'mistral')
            .toList(),
      );
      final plainScope = plain.scope(AiTransferPurpose.chat, scope.data);
      final admission = plan.entries.single.admission;
      plan = AiTransferReviewPlan([
        AiTransferReviewEntry(
          route,
          scope,
          admission,
          service.beginReview(scope),
          condition: AiTransferReviewCondition.earlierFilesIncluded,
        ),
        AiTransferReviewEntry(
          plain,
          plainScope,
          admission,
          service.beginReview(plainScope),
          condition: AiTransferReviewCondition.earlierFilesOmitted,
        ),
      ], () => current);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await mount(tester, scale: 1.6, theme: AppTheme.dark);
      if (_captureUi) {
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            '/tmp/apple-ai-consent-ui/conditional-routes-top.png',
          ),
        );
      }
      expect(find.text('If earlier files are included'), findsOneWidget);
      await tester.ensureVisible(find.text('If earlier files are omitted'));
      await tester.pumpAndSettle();
      if (_captureUi) {
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            '/tmp/apple-ai-consent-ui/conditional-routes-bottom.png',
          ),
        );
      }
      expect(
        find.text('If earlier files are omitted').hitTestable(),
        findsOneWidget,
      );
      expect(find.textContaining('For the chat reply'), findsOneWidget);
      expect(
        plan.entries.map((entry) => entry.scope.fingerprint).toSet(),
        hasLength(2),
      );
      expect(tester.takeException(), isNull);
    },
  );

  for (final scenario in [
    (
      name: 'phone_light',
      size: const Size(390, 844),
      dark: false,
      scale: 1.0,
      locale: 'en',
    ),
    (
      name: 'phone_dark_large',
      size: const Size(390, 844),
      dark: true,
      scale: 1.8,
      locale: 'en',
    ),
    (
      name: 'tablet_rtl',
      size: const Size(834, 1194),
      dark: false,
      scale: 1.3,
      locale: 'ar',
    ),
    (
      name: 'desktop_dark',
      size: const Size(1440, 1000),
      dark: true,
      scale: 1.0,
      locale: 'en',
    ),
  ]) {
    testWidgets('review layout ${scenario.name}', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = scenario.size;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await mount(
        tester,
        theme: scenario.dark ? AppTheme.dark : AppTheme.light,
        locale: Locale(scenario.locale),
        scale: scenario.scale,
      );
      expect(tester.takeException(), isNull);
      if (scenario.name == 'phone_dark_large') {
        // The former golden clipped the primary action below the frame.
        final frame = tester.getRect(find.byType(OpenCornerBox));
        final allow = tester.getRect(find.byType(AppDialogButton).last);
        expect(allow.top, greaterThanOrEqualTo(frame.top));
        expect(allow.bottom, lessThanOrEqualTo(frame.bottom));
      }
      if (scenario.locale != 'ar' || _arabicFonts.isNotEmpty) {
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            scenario.locale == 'ar'
                ? '/tmp/apple-ai-consent-ui/tablet_rtl.png'
                : 'goldens/ai_review_${scenario.name}.png',
          ),
        );
      }
      final expansion = find.byType(ExpansionTile);
      await tester.ensureVisible(expansion);
      await tester.tap(expansion);
      await tester.pumpAndSettle();
      expect(
        find.text('Representative model hosting organization 159'),
        findsOneWidget,
      );
      final lastRecipient = find.text(
        'Representative model hosting organization 159',
      );
      await tester.ensureVisible(lastRecipient);
      await tester.pumpAndSettle();
      expect(lastRecipient.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}

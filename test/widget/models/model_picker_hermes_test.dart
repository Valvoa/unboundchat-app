// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_picker_agents.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_app.dart';
import '../../helpers/open_rail_golden_harness.dart';
import '../../helpers/test_provider_overrides.dart';
import 'model_picker_fixtures.dart';

class _Catalog extends Mock implements OpenRouterService {}

class _FailedModels extends ModelsNotifier {
  _FailedModels({required this.classified});

  final bool classified;

  @override
  ModelsState build() {
    super.build();
    return ModelsState(
      error: 'private provider details',
      failure: classified ? ModelCatalogFailure.providerErrors : null,
    );
  }

  @override
  Future<void> fetchModels({
    bool forceRefresh = false,
    bool isAppStart = false,
  }) async {}
}

void main() {
  late List<String> logs;
  setUp(() async {
    await initTestPreferences();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  for (final completes in [false, true]) {
    testWidgets(
      'picker adds no duplicate catalog lifecycle completes=$completes',
      (tester) async {
        final updates = StreamController<ChatEngineCatalog>();
        addTearDown(updates.close);
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              chatEngineCatalogProvider.overrideWith((_) => updates.stream),
            ],
            child: Scaffold(
              body: ModelPickerAgents(searchQuery: '', onSelected: (_) {}),
            ),
          ),
        );
        await tester.pump();
        if (completes) {
          updates.add(pickerAgents);
          await tester.pumpAndSettle();
          updates.add(pickerAgents);
          await tester.pumpAndSettle();
          expect(find.text('Home agent'), findsOneWidget);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        // The real data provider owns paired load events. An overridden catalog
        // has no load diagnostics, even on repeated updates or early disposal.
        expect(
          logs.where(
            (line) => line.contains('event=model.engine_catalog_load.'),
          ),
          isEmpty,
        );
      },
    );
  }

  for (final form in [
    OpenRailFormFactor.foldableClosed,
    OpenRailFormFactor.foldable,
    OpenRailFormFactor.tabletLandscape,
    OpenRailFormFactor.desktopHalf,
    OpenRailFormFactor.desktop,
  ]) {
    for (final dark in [false, true]) {
      testWidgets(
        'Hermes picker $form dark=$dark, large RTL text and keyboard',
        (tester) async {
          final setup = createTestOverrides(models: pickerModels);
          final semantics = tester.ensureSemantics();
          await pumpOpenRailGolden(
            tester,
            home: const PickerLaunch(),
            formFactor: form,
            brightness: dark ? Brightness.dark : Brightness.light,
            accent: AccentPresets.all[dark ? 5 : 6].color,
            locale: const Locale('ar'),
            textDirection: TextDirection.rtl,
            textScale: 2,
            reduceMotion: dark,
            overrides: [
              ...setup.overrides,
              chatEngineCatalogProvider.overrideWith(
                (_) => Stream.value(pickerAgents),
              ),
            ],
          );
          await tester.tap(find.text('Open picker'));
          await tester.pumpAndSettle();
          final l10n = AppLocalizations.of(
            tester.element(find.byType(ModelSelectionScreen)),
          )!;
          await tester.tap(find.text(l10n.hermesAgents).first);
          await tester.pumpAndSettle();
          final row = find.byKey(const ValueKey('engine-agent-home'));
          expect(tester.getSize(row).height, greaterThanOrEqualTo(44));
          expect(
            tester.getSemantics(row).getSemanticsData().label,
            contains('Home agent'),
          );
          Focus.of(tester.element(find.text('Home agent'))).requestFocus();
          await tester.pumpAndSettle();
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();
          expect(find.byType(ModelSelectionScreen), findsNothing);
          expect(tester.takeException(), isNull);
          expect(
            logs.join(),
            contains('event=model.picker_filter.observed filter=hermes'),
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await setup.db.close();
          semantics.dispose();
        },
      );
    }
  }

  testWidgets('Hermes filter uses search and leaves offline agents disabled', (
    tester,
  ) async {
    final setup = createTestOverrides();
    addTearDown(setup.db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...setup.overrides,
          chatEngineCatalogProvider.overrideWith(
            (_) => Stream.value(pickerAgents),
          ),
        ],
        child: const ModelSelectionScreen(includeAgents: true),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Agents'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Interactive>(
            find.byKey(const ValueKey('engine-agent-garden')),
          )
          .enabled,
      isFalse,
    );
    await tester.enterText(find.byType(TextField), 'TRAVEL');
    await tester.pumpAndSettle();
    expect(find.text('Family travel and weekend planning'), findsOneWidget);
    expect(find.text('Home agent'), findsNothing);
    await tester.enterText(find.byType(TextField), 'no such agent');
    await tester.pumpAndSettle();
    expect(find.text('No results found'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final state in [
    ChatEngineCatalogState.signedOut,
    ChatEngineCatalogState.unavailable,
  ]) {
    testWidgets('catalog readiness fallback is logged: $state', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(
                ChatEngineCatalog(state: state, agents: pickerAgents.agents),
              ),
            ),
          ],
          child: Scaffold(
            body: ModelPickerAgents(searchQuery: '', onSelected: (_) {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(
          state == ChatEngineCatalogState.signedOut
              ? 'Signed out'
              : 'Unavailable',
        ),
        findsWidgets,
      );
      expect(logs.join(), contains('event=model.engine_catalog_load.degraded'));
      expect(logs.join(), contains('errorCode=agent_selection_unavailable'));
      expect(logs.join(), contains('errorRuntimeType=StateError'));
      expect(
        tester
            .widget<Interactive>(
              find.byKey(const ValueKey('engine-agent-home')),
            )
            .enabled,
        isFalse,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('agent load timeout is logged and Retry can recover', (
    tester,
  ) async {
    final pending = Completer<ChatEngineCatalog>();
    var reads = 0;
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatEngineCatalogProvider.overrideWith(
            (_) => ++reads == 1
                ? Stream.fromFuture(pending.future)
                : Stream.value(pickerAgents),
          ),
        ],
        child: Scaffold(
          body: ModelPickerAgents(searchQuery: '', onSelected: (_) {}),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(InteractionBudgets.provider + const Duration(seconds: 1));
    await tester.pump();
    expect(logs.join(), contains('event=model.engine_catalog_load.timed_out'));
    expect(logs.join(), contains('errorCode=async_read_failed'));
    expect(logs.join(), contains('errorCode=operation_timed_out'));
    expect(
      logs.where(
        (line) =>
            line.contains('event=model.engine_catalog_load.degraded') &&
            line.contains('errorCode=async_read_failed'),
      ),
      hasLength(1),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('Home agent'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final source in ['notifier', 'unclassified', 'provider', 'empty']) {
    testWidgets(
      'model catalog $source failure has one reporting owner and keeps Agents usable',
      (tester) async {
        final setup = createTestOverrides();
        addTearDown(setup.db.close);
        final catalog = _Catalog();
        when(() => catalog.isFreeTier).thenReturn(false);
        when(() => catalog.getModelsWithZdrInfo()).thenAnswer((_) async {
          if (source == 'empty') return [];
          throw StateError('private provider details');
        });
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...setup.overrides.where(
                (o) => o.origin != modelsNotifierProvider,
              ),
              if (source == 'notifier' || source == 'unclassified')
                modelsNotifierProvider.overrideWith(
                  () => _FailedModels(classified: source == 'notifier'),
                )
              else ...[
                asyncOpenRouterServiceProvider.overrideWith(
                  (_) async => catalog,
                ),
                asyncOpenAIServiceProvider.overrideWith((_) async => null),
                asyncGeminiServiceProvider.overrideWith((_) async => null),
                asyncCodexServiceProvider.overrideWith((_) async => null),
                enabledSelfHostedEndpointsProvider.overrideWithValue(const []),
              ],
              chatEngineCatalogProvider.overrideWith(
                (_) => Stream.value(pickerAgents),
              ),
            ],
            child: const ModelSelectionScreen(includeAgents: true),
          ),
        );
        await tester.pumpAndSettle();
        final ownerReported = source == 'provider';
        void expectOneFailure() {
          expect(logs.where((line) => line.contains(' ERROR ')), hasLength(1));
          expect(
            logs.where((line) => line.contains('event=model.list_load.failed')),
            hasLength(ownerReported ? 0 : 1),
          );
          expect(
            logs.where(
              (line) => line.contains('event=model.catalog_provider.failed'),
            ),
            hasLength(ownerReported ? 1 : 0),
          );
          expect(
            logs.join(),
            contains(
              source == 'unclassified'
                  ? 'errorCode=async_read_failed'
                  : 'errorCode=model_catalog_provider_errors',
            ),
          );
          expect(logs.join(), isNot(contains('private provider details')));
        }

        expectOneFailure();
        await tester.tap(find.text('Agents'));
        await tester.pumpAndSettle();
        expect(find.text('Home agent'), findsOneWidget);
        expect(
          tester
              .widget<Interactive>(
                find.byKey(const ValueKey('engine-agent-home')),
              )
              .enabled,
          isTrue,
        );
        await tester.tap(find.text('All'));
        await tester.pumpAndSettle();
        expectOneFailure();
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}

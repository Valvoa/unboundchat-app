// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/new_agent_chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/models/data/providers/model_settings_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/domain/model_settings.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_row.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

// Representative catalog, not an assertion of live provider availability.
final _models = [
  for (var i = 0; i < 400; i++)
    UnifiedModel(
      id: 'representative/model-$i',
      name: 'Representative reasoning model $i',
      provider: ApiProviderType.openRouter,
      contextLength: 128000,
      supportsTools: true,
      supportsVision: i.isEven,
      supportsReasoning: true,
    ),
];

ChatEngineCatalog _catalog({bool selectedAvailable = true, int revision = 0}) =>
    ChatEngineCatalog(
      agents: [
        for (var i = 0; i < 6; i++)
          ChatAgentEngine(
            engine: HermesEngine(gatewayId: _gatewayId(i)),
            label: i == 5 ? 'Other agent revision $revision' : 'Agent $i',
            availability: i == 0 && !selectedAvailable
                ? ConversationListAvailability.unavailable
                : ConversationListAvailability.available,
            canCreateDraft: i != 0 || selectedAvailable,
          ),
      ],
    );

String _gatewayId(int index) =>
    'gw-byoc-${index.toRadixString(16).padLeft(32, '0')}';

class _CountingSettings extends ModelSettingsNotifier {
  int rowChecks = 0;

  @override
  Map<String, ModelSettings> build() => {};

  @override
  bool hasCustomSettings(String modelKey) {
    rowChecks++;
    return super.hasCustomSettings(modelKey);
  }
}

Future<Map<String, int>> _buildsDuring(Future<void> Function() action) async {
  final builds = <String, int>{};
  final previous = debugOnRebuildDirtyWidget;
  debugOnRebuildDirtyWidget = (element, builtOnce) {
    previous?.call(element, builtOnce);
    builds.update(
      element.widget.runtimeType.toString(),
      (count) => count + 1,
      ifAbsent: () => 1,
    );
  };
  try {
    await action();
  } finally {
    debugOnRebuildDirtyWidget = previous;
  }
  return builds;
}

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  Future<void> phone(WidgetTester tester) async {
    tester.view.physicalSize = const Size(412, 892);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
  }

  for (final variant in [
    (keyboard: false, reduced: false),
    (keyboard: true, reduced: false),
    (keyboard: false, reduced: true),
    (keyboard: true, reduced: true),
  ]) {
    final keyboard = variant.keyboard;
    final description = keyboard
        ? 'keyboard frames do not reconstruct the 400-model picker'
        : '400-model picker constructs only viewport model rows';
    testWidgets('$description reducedMotion=${variant.reduced}', (
      tester,
    ) async {
      await phone(tester);
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          FakeAccessibilityFeatures(disableAnimations: variant.reduced);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      final setup = createTestOverrides(models: _models);
      addTearDown(setup.db.close);
      for (var i = 0; i < 30; i++) {
        await insertTestConversation(
          setup.db,
          title: 'Representative saved conversation $i',
          modelId: _models[i].id,
          providerId: _models[i].provider.name,
        );
      }
      final settings = _CountingSettings();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...setup.overrides,
            modelSettingsProvider.overrideWith(() => settings),
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(_catalog()),
            ),
            recentModelsWithDataProvider.overrideWithValue(
              _models.take(4).toList(),
            ),
          ],
          child: const ModelSelectionScreen(includeAgents: true),
        ),
      );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      });
      await tester.pumpAndSettle();
      if (keyboard) {
        // Focus settles before changing metrics, as on Android's IME frames.
        await tester.tap(find.byType(TextField));
        await tester.pumpAndSettle();
        settings.rowChecks = 0;
        final builds = await _buildsDuring(() async {
          for (final inset in [60.0, 120.0, 180.0, 240.0, 300.0]) {
            tester.view.viewInsets = FakeViewPadding(bottom: inset);
            await tester.pump(const Duration(milliseconds: 8));
          }
        });
        debugPrint(
          'NEW_CHAT_WORK keyboard '
          'pickerBuilds=${builds['ModelSelectionScreen'] ?? 0} '
          'rowChecks=${settings.rowChecks}',
        );
        expect(builds['ModelSelectionScreen'] ?? 0, 0);
        expect(settings.rowChecks, 0);
      } else {
        debugPrint('NEW_CHAT_WORK open rowChecks=${settings.rowChecks}');
        expect(settings.rowChecks, inExclusiveRange(0, 80));
        expect(find.byType(ModelRow).evaluate().length, lessThan(30));
        // Deferred rows retain search and accessibility at the catalog tail.
        await tester.enterText(find.byType(TextField), 'model 399');
        await tester.pumpAndSettle();
        expect(find.text(_models.last.name), findsOneWidget);
        final semantics = tester.ensureSemantics();
        expect(
          tester.getSemantics(find.byType(ModelRow)).getSemanticsData().label,
          contains(_models.last.name),
        );
        semantics.dispose();
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('other agent catalog events do not rebuild the new composer', (
    tester,
  ) async {
    await phone(tester);
    final updates = StreamController<ChatEngineCatalog>();
    addTearDown(updates.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatEngineCatalogProvider.overrideWith((_) => updates.stream),
        ],
        child: NewAgentChatScreen(
          engine: HermesEngine(gatewayId: _gatewayId(0)),
        ),
      ),
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });
    updates.add(_catalog());
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), 'Keep my draft');
    await tester.pumpAndSettle();
    final builds = await _buildsDuring(() async {
      for (var i = 1; i <= 10; i++) {
        updates.add(_catalog(revision: i));
        await tester.pump();
      }
    });
    debugPrint(
      'NEW_CHAT_WORK other_agent '
      'composer=${builds['_NewAgentChatComposer'] ?? 0} '
      'header=${builds['HermesChatHeader'] ?? 0} '
      'input=${builds['HermesChatInput'] ?? 0}',
    );
    expect(builds['_NewAgentChatComposer'] ?? 0, 0);
    expect(builds['HermesChatInput'] ?? 0, 0);
    expect(builds['HermesChatHeader'] ?? 0, 0);
    updates.add(_catalog(selectedAvailable: false));
    await tester.pumpAndSettle();
    expect(
      tester.widget<HermesChatInput>(find.byType(HermesChatInput)).enabled,
      isFalse,
    );
    expect(
      tester.widget<HermesChatHeader>(find.byType(HermesChatHeader)).connected,
      isFalse,
    );
    updates.add(_catalog());
    await tester.pumpAndSettle();
    expect(
      tester.widget<HermesChatInput>(find.byType(HermesChatInput)).enabled,
      isTrue,
    );
    expect(
      tester.widget<EditableText>(find.byType(EditableText)).controller.text,
      'Keep my draft',
    );
    expect(tester.takeException(), isNull);
  });
}

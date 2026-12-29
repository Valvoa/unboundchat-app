// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/domain/model_capability.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_capability_overrides_section.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_settings_sheet.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/api/gemini_service.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

Finder _interactiveLabelled(String label) =>
    find.byWidgetPredicate((w) => w is Interactive && w.semanticLabel == label);

final _gemini = UnifiedModel.fromGemini(
  const GeminiModel(id: 'gemini-3.8-flash', name: 'Gemini 3.8 Flash'),
);
const _chatGpt = UnifiedModel(
  id: 'gpt-5.2-codex',
  name: 'GPT-5.2 Codex',
  provider: ApiProviderType.chatGpt,
  supportsReasoning: true,
  supportsTools: true,
);

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  testWidgets('ChatGPT settings show only supported model controls', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (overrides: overrides, db: _) = createTestOverrides();
    final l10n = lookupAppLocalizations(const Locale('en'));

    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: const Scaffold(
          body: ModelSettingsSheet(model: _chatGpt, asPane: true),
        ),
      ),
    );
    await tester.pump();

    expect(find.text(l10n.temperature), findsNothing);
    expect(find.text(l10n.maxTokens), findsNothing);
    expect(find.text(l10n.contextMessages), findsOneWidget);
    expect(find.text(l10n.thinkingEffort), findsOneWidget);
  });

  testWidgets('model settings offer localized per-capability overrides', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (overrides: overrides, db: _) = createTestOverrides();
    final l10n = lookupAppLocalizations(const Locale('de'));

    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('de'),
        overrides: overrides,
        child: Scaffold(body: ModelSettingsSheet(model: _gemini, asPane: true)),
      ),
    );
    await tester.pump();

    expect(find.text(l10n.modelCapabilitiesTitle), findsOneWidget);
    expect(find.text(l10n.modelCapabilityImages), findsOneWidget);
    expect(find.text(l10n.modelCapabilityAudio), findsOneWidget);
    expect(find.text(l10n.modelCapabilityDocuments), findsOneWidget);
    // Google direct cannot carry tool definitions, so none is offered.
    expect(find.text(l10n.modelCapabilityTools), findsNothing);
    expect(find.text(l10n.modelCapabilityDetectedSupported), findsNWidgets(3));

    final imagesOff = _interactiveLabelled(
      l10n.modelCapabilityOptionSemantics(l10n.modelCapabilityImages, l10n.off),
    );
    final imagesAuto = _interactiveLabelled(
      l10n.modelCapabilityOptionSemantics(
        l10n.modelCapabilityImages,
        l10n.modelCapabilityAuto,
      ),
    );
    expect(tester.widget<Interactive>(imagesAuto).active, isTrue);

    await tester.tap(imagesOff);
    await tester.pump();

    expect(tester.widget<Interactive>(imagesOff).active, isTrue);
    expect(tester.widget<Interactive>(imagesAuto).active, isFalse);
  });

  testWidgets('choosing Auto reports null so the override is removed', (
    tester,
  ) async {
    final changes = <(ModelCapability, bool?)>[];
    final l10n = lookupAppLocalizations(const Locale('en'));

    final (overrides: overrides, db: _) = createTestOverrides();

    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: Scaffold(
          body: ModelCapabilityOverridesSection(
            model: _gemini,
            overrides: const {ModelCapability.audio: false},
            onChanged: (capability, value) => changes.add((capability, value)),
          ),
        ),
      ),
    );
    await tester.pump();

    final audioAuto = _interactiveLabelled(
      l10n.modelCapabilityOptionSemantics(
        l10n.modelCapabilityAudio,
        l10n.modelCapabilityAuto,
      ),
    );
    final audioOn = _interactiveLabelled(
      l10n.modelCapabilityOptionSemantics(
        l10n.modelCapabilityAudio,
        l10n.modelCapabilityOn,
      ),
    );
    await tester.tap(audioOn);
    await tester.tap(audioAuto);

    expect(changes, [
      (ModelCapability.audio, true),
      (ModelCapability.audio, null),
    ]);
  });
}

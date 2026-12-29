// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/identity_pinned_reader.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/presentation/widgets/helper_model_picker_sheet.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/services/agent/runtime/tools/audio/audio_transcription_route.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:mocktail/mocktail.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/test_app.dart';

class _SelfHosted extends Mock implements SelfHostedService {}

const models = [
  UnifiedModel(
    id: 'gpt-4o',
    name: 'Ordinary GPT',
    provider: ApiProviderType.openAi,
  ),
  UnifiedModel(
    id: 'gemini-text',
    name: 'Text Gemini',
    provider: ApiProviderType.google,
  ),
  UnifiedModel(
    id: 'gpt-4o-audio-preview',
    name: 'Audio GPT',
    provider: ApiProviderType.openAi,
    supportsAudio: true,
  ),
  UnifiedModel(
    id: 'gemini-audio',
    name: 'Audio Gemini',
    provider: ApiProviderType.google,
    supportsAudio: true,
  ),
  UnifiedModel(
    id: 'gpt-4o-audio',
    name: 'Responses audio',
    provider: ApiProviderType.chatGpt,
    supportsAudio: true,
  ),
  UnifiedModel(
    id: 'endpoint/audio',
    name: 'Self-hosted audio',
    provider: ApiProviderType.selfHosted,
    supportsAudio: true,
  ),
  UnifiedModel(
    id: 'broken',
    name: 'Invalid endpoint',
    provider: ApiProviderType.selfHosted,
    supportsAudio: true,
  ),
];

class _Models extends ModelsNotifier {
  @override
  ModelsState build() {
    super.build();
    return const ModelsState(models: models);
  }
}

void main() {
  testWidgets(
    'transcription picker offers exactly the executable audio transports',
    (tester) async {
      await initTestPreferences();
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      final overrides = [
        modelsNotifierProvider.overrideWith(_Models.new),
        asyncOpenAIServiceProvider.overrideWith(
          (_) async => MockOpenAIService(),
        ),
        asyncGeminiServiceProvider.overrideWith(
          (_) async => MockGeminiService(),
        ),
        selfHostedServiceProvider.overrideWith(
          (_, endpoint) async => _SelfHosted(),
        ),
      ];
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: HelperModelPickerSheet(
              scrollController: scroll,
              selectedModelKey: null,
              title: 'Transcription',
              hint: 'Choose',
              filterAudioCapable: true,
              onModelSelected: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HelperModelPickerSheet)),
      );
      final reader = container.read(
        identityPinnedReaderProvider(container.read(localDataIdentityProvider)),
      );
      for (final model in models) {
        final route = await AudioTranscriptionRoute.resolve(
          reader,
          model.uniqueKey,
          model,
        );
        final expected = [
          'Audio GPT',
          'Audio Gemini',
          'Self-hosted audio',
        ].contains(model.name);
        expect(route != null, expected, reason: model.name);
        expect(
          find.text(model.name),
          expected ? findsOneWidget : findsNothing,
          reason: model.name,
        );
      }
    },
  );
}

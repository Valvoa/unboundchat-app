// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/shared/widgets/provider_chip.dart';

void main() {
  for (final (provider, id, expected) in [
    (ApiProviderType.openRouter, 'anthropic/claude', 'OR'),
    (ApiProviderType.openAi, 'gpt-4o', 'OA'),
    (ApiProviderType.chatGpt, 'gpt-4o', 'OA'),
    (ApiProviderType.google, 'gemini-2.0-flash', 'G'),
    (ApiProviderType.selfHosted, 'private-model', 'SH'),
  ]) {
    testWidgets('$provider uses its routing provider monogram', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: Scaffold(
            body: ProviderChip(
              model: UnifiedModel(id: id, name: id, provider: provider),
            ),
          ),
        ),
      );
      expect(find.text(expected), findsOneWidget);
    });
  }

  for (final theme in [AppTheme.light, AppTheme.dark]) {
    testWidgets(
      'provider tint uses semantic brand color in ${theme.brightness}',
      (tester) async {
        final chroma = theme.extension<AppChroma>()!;
        for (final (provider, color) in [
          (ApiProviderType.openRouter, chroma.pRouter),
          (ApiProviderType.openAi, chroma.pOpenAI),
          (ApiProviderType.chatGpt, chroma.pOpenAI),
          (ApiProviderType.google, chroma.pGoogle),
          (ApiProviderType.selfHosted, chroma.pSelf),
        ]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: theme,
              home: Scaffold(
                body: ProviderChip(
                  mode: ProviderChipMode.tint,
                  model: UnifiedModel(
                    id: provider.name,
                    name: provider.name,
                    provider: provider,
                  ),
                ),
              ),
            ),
          );
          final tile = tester.widget<Container>(find.byType(Container).last);
          expect(
            (tile.decoration! as BoxDecoration).color,
            color.withValues(alpha: .18),
          );
          expect(
            tester.widget<Text>(find.byType(Text).last).style!.color,
            color,
          );
        }
      },
    );
  }
}

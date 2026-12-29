// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/page_transitions.dart';
import '../../../../../core/widgets/section_header.dart';
import '../../../../../services/helpers/helper_model_notifier.dart';
import '../../../data/providers/model_routing_settings_provider.dart';
import '../../../domain/model_routing_settings.dart';
import '../settings_toggle_row.dart';
import '../../screens/helper_models_screen.dart';
import '../settings_card.dart';
import '../settings_row.dart';

/// Model routing (P115): the helper-model assignments, surfaced as an
/// advanced concern. Moved out of the everyday Chat section — everyday
/// users pick a persona; which model handles naming/transcription/worker
/// duty is power-user routing.
class ModelRoutingSection extends StatelessWidget {
  const ModelRoutingSection({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.modelRoutingTitle),
        SettingsCard(children: modelRoutingSectionTiles()),
      ],
    );
  }
}

/// Tile list shared by [ModelRoutingSection] (mobile Advanced screen) and
/// `DesktopSettingsShell`'s AI category page.
List<Widget> modelRoutingSectionTiles() {
  return const [ModelRoutingPreferencesTiles(), HelperModelsTile()];
}

class HelperModelsTile extends ConsumerWidget {
  const HelperModelsTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final settings = ref.watch(helperModelSettingsProvider);
    final helpers = [
      settings.chatNamingEnabled,
      settings.audioTranscriptionEnabled,
      settings.audioPlaybackEnabled,
    ];
    final enabledCount = helpers.where((e) => e).length;

    return SettingsRow(
      icon: AppIcons.autoFixHigh,
      title: l10n.helperModels,
      subtitle: l10n.helperModelsSubtitle,
      rightText: '$enabledCount/${helpers.length}',
      onTap: () => Navigator.push(
        context,
        platformPageRoute(builder: (_) => const HelperModelsScreen()),
      ),
    );
  }
}

/// The same quality controls appear in mobile Advanced and desktop AI settings.
class ModelRoutingPreferencesTiles extends ConsumerWidget {
  const ModelRoutingPreferencesTiles({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final preferences = ref.watch(modelRoutingSettingsProvider);
    final settings = preferences.value ?? const ModelRoutingSettings();
    Future<void> save(ModelRoutingSettings next) async {
      try {
        await ref.read(modelRoutingSettingsProvider.notifier).setSettings(next);
        // log-hygiene: ignore Failure is rendered by the AsyncError retry row below.
      } catch (error) {
        // The failed choice remains disabled until Retry reloads durable state.
      }
    }

    return Column(
      children: [
        if (preferences.hasError)
          SettingsRow(
            icon: AppIcons.router,
            title: l10n.errorBoundaryTitle,
            subtitle: l10n.retry,
            onTap: () => ref.invalidate(modelRoutingSettingsProvider),
          ),
        SettingsToggleRow(
          icon: AppIcons.router,
          title: l10n.modelRoutingExacto,
          subtitle: l10n.modelRoutingExactoDescription,
          subtitleMaxLines: null,
          value: settings.exactoEnabled,
          onChanged: preferences.isLoading || preferences.hasError
              ? null
              : (enabled) => save(
                  ModelRoutingSettings(
                    exactoEnabled: enabled,
                    nonQuantizedOnly: settings.nonQuantizedOnly,
                  ),
                ),
        ),
        SettingsToggleRow(
          icon: AppIcons.tune,
          title: l10n.modelRoutingNonQuantized,
          subtitle: l10n.modelRoutingNonQuantizedDescription,
          subtitleMaxLines: null,
          value: settings.nonQuantizedOnly,
          onChanged: preferences.isLoading || preferences.hasError
              ? null
              : (enabled) => save(
                  ModelRoutingSettings(
                    exactoEnabled: settings.exactoEnabled,
                    nonQuantizedOnly: enabled,
                  ),
                ),
        ),
      ],
    );
  }
}

// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/helpers/helper_model_notifier.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../widgets/helper_model_picker_sheet.dart';
import '../widgets/settings_card.dart';
import '../widgets/settings_row.dart';
import '../widgets/settings_scaffold.dart';
import '../widgets/settings_toggle_row.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

class HelperModelsScreen extends ConsumerStatefulWidget {
  const HelperModelsScreen({super.key});

  @override
  ConsumerState<HelperModelsScreen> createState() => _HelperModelsScreenState();
}

class _HelperModelsScreenState extends ConsumerState<HelperModelsScreen> {
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _waitForLoad();
  }

  Future<void> _waitForLoad() async {
    try {
      final loaded = await boundedOr(
        Future<bool>.sync(() async {
          await ref.read(helperModelSettingsProvider.notifier).waitForLoad();
          return true;
        }),
        fallback: false,
        within: InteractionBudgets.storage,
        onFailure: LogEvents.settingsHelperModelsLoadDegraded,
      );
      if (!loaded && mounted) {
        final l10n = AppLocalizations.of(context)!;
        AppFeedback.warning(context, l10n.couldNotLoadThisSection);
      }

      runDetachedAction(
        event: LogEvents.settingsHelperModelsCatalogDegraded,
        within: InteractionBudgets.network,
        action: ref.read(modelsNotifierProvider.notifier).fetchModels,
      );
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final settings = ref.watch(helperModelSettingsProvider);
    final modelsState = ref.watch(modelsNotifierProvider);

    return SettingsScaffold(
      title: l10n.helperModels,
      child: _isLoading
          ? Center(
              child: CircularProgressIndicator(color: context.chroma.accent),
            )
          : ListView(
              padding: EdgeInsets.only(
                top: AppSpacing.s,
                bottom: 24 + MediaQuery.of(context).padding.bottom,
              ),
              children: [
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(
                    AppSpacing.l,
                    AppSpacing.l,
                    AppSpacing.l,
                    AppSpacing.s,
                  ),
                  child: Text(
                    l10n.helperModelsSubtitle,
                    style: AppTypography.supporting.copyWith(
                      color: context.chroma.textTertiary,
                    ),
                  ),
                ),
                SectionHeader(label: l10n.autoGenerateChatTitles),
                _ToggleSection(
                  icon: AppIcons.autoFixHigh,
                  title: l10n.autoGenerateChatTitles,
                  subtitle: l10n.useAIToCreateDescriptiveTitles,
                  enabled: settings.chatNamingEnabled,
                  modelKey: settings.chatNamingModelKey,
                  modelsState: modelsState,
                  onToggle: (v) {
                    ref
                        .read(helperModelSettingsProvider.notifier)
                        .setChatNamingEnabled(v);
                    if (v && modelsState.models.isEmpty) {
                      ref.read(modelsNotifierProvider.notifier).fetchModels();
                    }
                  },
                  onPick: () => _showModelPicker(
                    selectedModelKey: settings.chatNamingModelKey,
                    onModelSelected: (key) => ref
                        .read(helperModelSettingsProvider.notifier)
                        .setChatNamingModelKey(key),
                  ),
                ),
                const SizedBox(height: AppSpacing.m),
                SectionHeader(label: l10n.audioTranscription),
                _ToggleSection(
                  icon: AppIcons.mic,
                  title: l10n.audioTranscription,
                  subtitle: l10n.audioTranscriptionDescription,
                  enabled: settings.audioTranscriptionEnabled,
                  modelKey: settings.audioTranscriptionModelKey,
                  modelsState: modelsState,
                  onToggle: (v) {
                    ref
                        .read(helperModelSettingsProvider.notifier)
                        .setAudioTranscriptionEnabled(v);
                    if (v && modelsState.models.isEmpty) {
                      ref.read(modelsNotifierProvider.notifier).fetchModels();
                    }
                  },
                  onPick: () => _showModelPicker(
                    selectedModelKey: settings.audioTranscriptionModelKey,
                    filterAudioCapable: true,
                    onModelSelected: (key) => ref
                        .read(helperModelSettingsProvider.notifier)
                        .setAudioTranscriptionModelKey(key),
                  ),
                ),
                const SizedBox(height: AppSpacing.m),
                SectionHeader(label: l10n.audioPlayback),
                _ToggleSection(
                  icon: AppIcons.volumeUp,
                  title: l10n.audioPlayback,
                  subtitle: l10n.audioPlaybackDescription,
                  enabled: settings.audioPlaybackEnabled,
                  modelKey: settings.audioPlaybackModelKey,
                  modelsState: modelsState,
                  onToggle: (v) {
                    ref
                        .read(helperModelSettingsProvider.notifier)
                        .setAudioPlaybackEnabled(v);
                    if (v && modelsState.models.isEmpty) {
                      ref.read(modelsNotifierProvider.notifier).fetchModels();
                    }
                  },
                  onPick: () => _showModelPicker(
                    selectedModelKey: settings.audioPlaybackModelKey,
                    filterAudioOutput: true,
                    onModelSelected: (key) => ref
                        .read(helperModelSettingsProvider.notifier)
                        .setAudioPlaybackModelKey(key),
                  ),
                ),
              ],
            ),
    );
  }

  void _showModelPicker({
    required String? selectedModelKey,
    required ValueChanged<String> onModelSelected,
    bool filterAudioCapable = false,
    bool filterAudioOutput = false,
  }) {
    final l10n = AppLocalizations.of(context)!;
    final modelsState = ref.read(modelsNotifierProvider);
    if (modelsState.models.isEmpty && !modelsState.isLoading) {
      ref.read(modelsNotifierProvider.notifier).fetchModels();
    }

    showAppSheet(
      context: context,
      isScrollControlled: true,
      builder: (context) => DraggableScrollableSheet(
        initialChildSize: 0.6,
        minChildSize: 0.3,
        maxChildSize: 0.9,
        expand: false,
        builder: (context, scrollController) => HelperModelPickerSheet(
          scrollController: scrollController,
          selectedModelKey: selectedModelKey,
          title: l10n.selectHelperModel,
          hint: l10n.helperModelHint,
          filterAudioCapable: filterAudioCapable,
          filterAudioOutput: filterAudioOutput,
          onModelSelected: onModelSelected,
        ),
      ),
    );
  }
}

String _resolveModelLabel({
  required String? modelKey,
  required ModelsState modelsState,
  required String fallback,
}) {
  if (modelKey == null) return fallback;
  for (final model in modelsState.models) {
    if (model.uniqueKey == modelKey) return model.name;
  }
  if (modelsState.isLoading) return 'Loading...';
  final parts = modelKey.split(':');
  return parts.length > 1 ? parts.sublist(1).join(':') : modelKey;
}

class _ToggleSection extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final bool enabled;
  final String? modelKey;
  final ModelsState modelsState;
  final ValueChanged<bool> onToggle;
  final VoidCallback onPick;

  const _ToggleSection({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.enabled,
    required this.modelKey,
    required this.modelsState,
    required this.onToggle,
    required this.onPick,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final modelMissing = enabled && modelKey == null;
    final label = _resolveModelLabel(
      modelKey: modelKey,
      modelsState: modelsState,
      fallback: l10n.selectModel,
    );

    return SettingsCard(
      children: [
        SettingsToggleRow(
          icon: icon,
          title: title,
          subtitle: subtitle,
          value: enabled,
          onChanged: onToggle,
        ),
        Opacity(
          opacity: enabled ? 1 : .5,
          child: SettingsRow(
            icon: AppIcons.psychology,
            title: l10n.selectHelperModel,
            subtitle: label,
            titleColor: modelMissing ? context.chroma.danger : null,
            iconColor: modelMissing ? context.chroma.danger : null,
            trailing: modelsState.isLoading
                ? SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: context.chroma.accent,
                    ),
                  )
                : null,
            onTap: enabled ? onPick : null,
          ),
        ),
      ],
    );
  }
}

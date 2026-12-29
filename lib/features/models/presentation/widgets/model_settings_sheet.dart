// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../data/capabilities/model_family_id.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../chat/data/models/model_preset.dart';
import '../../../chat/data/providers/model_presets_provider.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../data/providers/model_capability_overrides_provider.dart';
import '../../data/providers/model_settings_provider.dart';
import '../../data/repositories/model_repository.dart';
import '../../domain/model_capability.dart';
import '../../domain/model_settings.dart';
import 'model_capability_overrides_section.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import '../../../../shared/widgets/open_rail/pixel_slider_thumb.dart';
import '../../../../shared/widgets/open_rail/kit/pill_segmented.dart';

class ModelSettingsScreen extends StatelessWidget {
  final UnifiedModel model;

  const ModelSettingsScreen({super.key, required this.model});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsScaffold(
      title: l10n.modelSettings,
      child: ModelSettingsSheet(model: model, asPane: true),
    );
  }
}

/// Bottom sheet for configuring model-specific settings
class ModelSettingsSheet extends ConsumerStatefulWidget {
  final UnifiedModel model;
  final bool asPane;

  const ModelSettingsSheet({
    super.key,
    required this.model,
    this.asPane = false,
  });

  @override
  ConsumerState<ModelSettingsSheet> createState() => _ModelSettingsSheetState();
}

class _ModelSettingsSheetState extends ConsumerState<ModelSettingsSheet> {
  // Core parameters
  late double _temperature;
  late TextEditingController _maxTokensController;
  String? _reasoningEffort;

  // Sampling parameters
  late TextEditingController _topPController;
  late TextEditingController _topKController;
  late TextEditingController _minPController;
  late TextEditingController _topAController;

  // Penalty parameters
  late TextEditingController _frequencyPenaltyController;
  late TextEditingController _presencePenaltyController;
  late TextEditingController _repetitionPenaltyController;

  // Context window
  late TextEditingController _contextLimitController;

  // Other parameters
  late TextEditingController _seedController;
  late TextEditingController _stopSequencesController;

  // Expand state
  bool _showAdvanced = false;
  bool _isSaving = false;
  late final Object? _settingsOwner;
  late final Object? _capabilitiesOwner;
  final _fieldErrors = <TextEditingController, String>{};

  // Pending capability overrides, saved with the other settings.
  final _capabilityOverrides = <ModelCapability, bool?>{};

  @override
  void initState() {
    super.initState();
    final settings = ref
        .read(modelSettingsProvider.notifier)
        .getSettings(widget.model.uniqueKey);

    _settingsOwner = ref.read(modelSettingsProvider.notifier).ownerToken;
    _capabilitiesOwner = ref
        .read(modelCapabilityOverridesProvider.notifier)
        .ownerToken;

    // Core
    _temperature = settings.temperature;
    _maxTokensController = TextEditingController(
      text: settings.maxTokens?.toString() ?? '',
    );
    _reasoningEffort = settings.reasoningEffort;

    // Sampling
    _topPController = TextEditingController(
      text: settings.topP?.toString() ?? '',
    );
    _topKController = TextEditingController(
      text: settings.topK?.toString() ?? '',
    );
    _minPController = TextEditingController(
      text: settings.minP?.toString() ?? '',
    );
    _topAController = TextEditingController(
      text: settings.topA?.toString() ?? '',
    );

    // Penalties
    _frequencyPenaltyController = TextEditingController(
      text: settings.frequencyPenalty?.toString() ?? '',
    );
    _presencePenaltyController = TextEditingController(
      text: settings.presencePenalty?.toString() ?? '',
    );
    _repetitionPenaltyController = TextEditingController(
      text: settings.repetitionPenalty?.toString() ?? '',
    );

    // Context window
    _contextLimitController = TextEditingController(
      text: settings.contextMessageLimit?.toString() ?? '',
    );

    // Other
    _seedController = TextEditingController(
      text: settings.seed?.toString() ?? '',
    );
    _stopSequencesController = TextEditingController(
      text: settings.stopSequences?.join('\n') ?? '',
    );

    // Auto-expand if any advanced params are set
    _showAdvanced = settings.hasAdvancedParameters;
  }

  @override
  void dispose() {
    _maxTokensController.dispose();
    _contextLimitController.dispose();
    _topPController.dispose();
    _topKController.dispose();
    _minPController.dispose();
    _topAController.dispose();
    _frequencyPenaltyController.dispose();
    _presencePenaltyController.dispose();
    _repetitionPenaltyController.dispose();
    _seedController.dispose();
    _stopSequencesController.dispose();
    super.dispose();
  }

  // The direct Google adapter does not implement effort configuration.
  bool get _supportsThinking =>
      widget.model.provider != ApiProviderType.google &&
      widget.model.supportsReasoning;

  bool get _supportsThinkingOff {
    if (widget.model.provider == ApiProviderType.openRouter) return true;
    if (widget.model.provider != ApiProviderType.openAi) return false;
    final family = ParsedModelId.parse('openai', widget.model.id);
    // The direct client documents `none` only for GPT-5.1 onward. Do not
    // invent an off value for o-series, Gemini or private server protocols.
    return family?.family == 'gpt' &&
        family?.version != null &&
        family!.version! >= ModelVersion.parse('5.1');
  }

  void _showParameterInfo(String title, String content) {
    showAppDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            Icon(
              AppIcons.infoOutline,
              color: Theme.of(context).colorScheme.primary,
            ),
            const SizedBox(width: 8),
            Expanded(child: Text(title)),
          ],
        ),
        content: SingleChildScrollView(
          child: Text(content, style: Theme.of(context).textTheme.bodyMedium),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(AppLocalizations.of(context)!.ok),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final capabilityOverrides = <ModelCapability, bool?>{
      ...ref
          .watch(modelCapabilityOverridesProvider)
          .userFor(widget.model.uniqueKey),
      ..._capabilityOverrides,
    };
    final hasCustomSettings =
        ref
            .watch(modelSettingsProvider.notifier)
            .hasCustomSettings(widget.model.uniqueKey) ||
        ref
            .watch(modelCapabilityOverridesProvider)
            .userFor(widget.model.uniqueKey)
            .isNotEmpty;

    final content = SingleChildScrollView(
      padding: EdgeInsets.only(
        left: AppSpacing.l,
        right: AppSpacing.l,
        top: AppSpacing.l,
        bottom: AppSpacing.l + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!widget.asPane) ...[
            Row(
              children: [
                Icon(AppIcons.tune, size: 20, color: context.chroma.accent),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Text(
                    l10n.modelSettings,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: context.chroma.textPrimary,
                    ),
                  ),
                ),
                if (hasCustomSettings)
                  Interactive(
                    style: InteractiveStyle.action,
                    onTap: _isSaving ? null : _resetToDefaults,
                    semanticLabel: l10n.reset,
                    child: Text(
                      l10n.reset,
                      style: const TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              widget.model.name,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: context.chroma.textTertiary,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ] else ...[
            Row(
              children: [
                Expanded(
                  child: Text(
                    widget.model.name,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                      color: context.chroma.textPrimary,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (hasCustomSettings)
                  Interactive(
                    style: InteractiveStyle.action,
                    onTap: _isSaving ? null : _resetToDefaults,
                    semanticLabel: l10n.reset,
                    child: Text(
                      l10n.reset,
                      style: const TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: AppSpacing.l),

          if (widget.model.provider != ApiProviderType.chatGpt) ...[
            // Presets section
            _buildPresetsSection(l10n),
            const SizedBox(height: AppSpacing.xl),

            // Temperature slider
            Row(
              children: [
                Expanded(
                  child: _FieldLabel(
                    label: l10n.temperature,
                    onInfoTap: () => _showParameterInfo(
                      l10n.temperatureInfoTitle,
                      l10n.temperatureInfoContent,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.s,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: context.chroma.accentContainer,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    _temperature.toStringAsFixed(2),
                    style: AppTypography.mono.copyWith(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: context.chroma.accent,
                      height: 1.2,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.s),
            SliderTheme(
              data: SliderThemeData(
                activeTrackColor: context.chroma.accent,
                inactiveTrackColor: context.chroma.surfaceRaised,
                thumbColor: context.chroma.accent,
                overlayColor: context.chroma.accentContainer,
                trackHeight: 4,
                thumbShape: PixelSliderThumbShape(
                  ringColor: context.chroma.accentContainer,
                ),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 18),
              ),
              child: Slider(
                value: _temperature,
                min: 0.0,
                max: 2.0,
                divisions: 40,
                onChanged: (value) => setState(() => _temperature = value),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Flexible(
                    child: Text(
                      l10n.focused,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 11,
                        color: context.chroma.textDisabled,
                      ),
                    ),
                  ),
                  Flexible(
                    child: Text(
                      l10n.creative,
                      textAlign: TextAlign.end,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 11,
                        color: context.chroma.textDisabled,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: AppSpacing.m),
            // Temperature preset pills
            SizedBox(
              width: double.infinity,
              child: Wrap(
                alignment: WrapAlignment.spaceEvenly,
                spacing: AppSpacing.s,
                runSpacing: AppSpacing.s,
                children: [
                  _TemperaturePresetButton(
                    label: l10n.temperaturePrecise,
                    value: 0.0,
                    currentValue: _temperature,
                    onTap: () => setState(() => _temperature = 0.0),
                  ),
                  _TemperaturePresetButton(
                    label: l10n.temperatureBalanced,
                    value: 0.7,
                    currentValue: _temperature,
                    onTap: () => setState(() => _temperature = 0.7),
                  ),
                  _TemperaturePresetButton(
                    label: l10n.temperatureCreative,
                    value: 1.5,
                    currentValue: _temperature,
                    onTap: () => setState(() => _temperature = 1.5),
                  ),
                ],
              ),
            ),
            const SizedBox(height: AppSpacing.xl),
          ],

          if (widget.model.provider != ApiProviderType.chatGpt) ...[
            // The Codex account backend rejects output-token limits.
            _FieldLabel(
              label: l10n.maxTokens,
              onInfoTap: () => _showParameterInfo(
                l10n.maxTokensInfoTitle,
                l10n.maxTokensInfoContent,
              ),
            ),
            const SizedBox(height: AppSpacing.s),
            _StyledTextField(
              controller: _maxTokensController,
              errorText: _fieldErrors[_maxTokensController],
              hintText: l10n.defaultNoLimit,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              onClear: () {
                _maxTokensController.clear();
                setState(() {});
              },
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              l10n.maxTokensDescription,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: context.chroma.textTertiary,
              ),
            ),
            const SizedBox(height: AppSpacing.xl),
          ],

          // Context message limit
          _FieldLabel(
            label: l10n.contextMessages,
            onInfoTap: () => _showParameterInfo(
              l10n.contextMessages,
              l10n.contextMessagesInfoContent,
            ),
          ),
          const SizedBox(height: AppSpacing.s),
          _StyledTextField(
            controller: _contextLimitController,
            errorText: _fieldErrors[_contextLimitController],
            hintText: '50',
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            onClear: () {
              _contextLimitController.clear();
              setState(() {});
            },
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            l10n.contextMessagesHelper,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 12,
              color: context.chroma.textTertiary,
            ),
          ),

          // Thinking effort (only for supported models)
          if (_supportsThinking) ...[
            const SizedBox(height: AppSpacing.xl),
            _FieldLabel(
              label: l10n.thinkingEffort,
              onInfoTap: () => _showParameterInfo(
                l10n.thinkingEffortInfoTitle,
                l10n.thinkingEffortInfoContent,
              ),
            ),
            const SizedBox(height: AppSpacing.s),
            PillSegmented<String?>(
              segments: [
                PillSegment(value: null, label: l10n.defaultLabel),
                if (_supportsThinkingOff)
                  PillSegment(value: 'none', label: l10n.off),
                PillSegment(value: 'low', label: l10n.low),
                PillSegment(value: 'medium', label: l10n.med),
                PillSegment(value: 'high', label: l10n.high),
              ],
              value: _reasoningEffort,
              onChanged: (effort) => setState(() => _reasoningEffort = effort),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              l10n.thinkingEffortDescription,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: context.chroma.textTertiary,
              ),
            ),
          ],

          if (widget.model.provider != ApiProviderType.chatGpt) ...[
            const SizedBox(height: AppSpacing.xl),
            ModelCapabilityOverridesSection(
              model: widget.model,
              overrides: {
                for (final entry in capabilityOverrides.entries)
                  if (entry.value != null) entry.key: entry.value!,
              },
              onChanged: (capability, value) => setState(() {
                _capabilityOverrides[capability] = value;
              }),
            ),

            // Advanced Settings Expandable Section
            const SizedBox(height: AppSpacing.xl),
            _buildAdvancedSettingsSection(l10n),
          ],

          const SizedBox(height: AppSpacing.xxl),

          // Save button
          Interactive(
            style: InteractiveStyle.cta,
            onTap: _isSaving ? null : _saveSettings,
            semanticLabel: l10n.saveSettings,
            child: Center(
              child: Text(
                l10n.saveSettings,
                style: const TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.15,
                ),
              ),
            ),
          ),
        ],
      ),
    );
    if (widget.asPane) return content;
    return SafeArea(child: content);
  }

  Widget _buildAdvancedSettingsSection(AppLocalizations l10n) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Expandable header
        Interactive(
          style: InteractiveStyle.action,
          onTap: () => setState(() => _showAdvanced = !_showAdvanced),
          semanticLabel: l10n.advancedSettings,
          child: Row(
            children: [
              Icon(
                _showAdvanced ? AppIcons.chevronDown : AppIcons.chevronRight,
                size: 16,
              ),
              const SizedBox(width: AppSpacing.xs),
              Flexible(
                child: Text(
                  l10n.advancedSettings,
                  style: const TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),

        // Advanced settings content
        if (_showAdvanced) ...[
          const SizedBox(height: AppSpacing.l),

          // Sampling Parameters Section
          _buildSectionHeader(l10n.samplingParameters),
          const SizedBox(height: AppSpacing.m),

          // Top P
          _buildNumberField(
            controller: _topPController,
            label: l10n.topP,
            infoTitle: l10n.topPInfoTitle,
            infoContent: l10n.topPInfoContent,
            hint: '0.0 - 1.0',
            allowDecimals: true,
          ),
          const SizedBox(height: 12),

          // Top K
          _buildNumberField(
            controller: _topKController,
            label: l10n.topK,
            infoTitle: l10n.topKInfoTitle,
            infoContent: l10n.topKInfoContent,
            hint: '1, 40, 100...',
            allowDecimals: false,
          ),
          const SizedBox(height: 12),

          // Min P
          _buildNumberField(
            controller: _minPController,
            label: l10n.minP,
            infoTitle: l10n.minPInfoTitle,
            infoContent: l10n.minPInfoContent,
            hint: '0.0 - 1.0',
            allowDecimals: true,
          ),
          const SizedBox(height: 12),

          // Top A
          _buildNumberField(
            controller: _topAController,
            label: l10n.topA,
            infoTitle: l10n.topAInfoTitle,
            infoContent: l10n.topAInfoContent,
            hint: '0.0 - 1.0',
            allowDecimals: true,
          ),

          const SizedBox(height: AppSpacing.xl),

          // Penalty Parameters Section
          _buildSectionHeader(l10n.penaltyParameters),
          const SizedBox(height: AppSpacing.m),

          // Frequency Penalty
          _buildNumberField(
            controller: _frequencyPenaltyController,
            label: l10n.frequencyPenalty,
            infoTitle: l10n.frequencyPenaltyInfoTitle,
            infoContent: l10n.frequencyPenaltyInfoContent,
            hint: '-2.0 - 2.0',
            allowDecimals: true,
            allowNegative: true,
          ),
          const SizedBox(height: 12),

          // Presence Penalty
          _buildNumberField(
            controller: _presencePenaltyController,
            label: l10n.presencePenalty,
            infoTitle: l10n.presencePenaltyInfoTitle,
            infoContent: l10n.presencePenaltyInfoContent,
            hint: '-2.0 - 2.0',
            allowDecimals: true,
            allowNegative: true,
          ),
          const SizedBox(height: 12),

          // Repetition Penalty
          _buildNumberField(
            controller: _repetitionPenaltyController,
            label: l10n.repetitionPenalty,
            infoTitle: l10n.repetitionPenaltyInfoTitle,
            infoContent: l10n.repetitionPenaltyInfoContent,
            hint: '0.0 - 2.0',
            allowDecimals: true,
          ),

          const SizedBox(height: AppSpacing.xl),

          // Other Parameters Section
          _buildSectionHeader(l10n.otherParameters),
          const SizedBox(height: AppSpacing.m),

          // Seed
          _buildNumberField(
            controller: _seedController,
            label: l10n.seed,
            infoTitle: l10n.seedInfoTitle,
            infoContent: l10n.seedInfoContent,
            hint: '12345',
            allowDecimals: false,
            allowNegative: true,
          ),
          const SizedBox(height: 12),

          // Stop Sequences
          _buildStopSequencesField(),
        ],
      ],
    );
  }

  Widget _buildSectionHeader(String title) {
    return Text(
      title.toUpperCase(),
      style: AppTypography.mono.copyWith(
        fontSize: 11,
        fontWeight: FontWeight.w600,
        color: context.chroma.textTertiary,
        letterSpacing: 0.88,
      ),
    );
  }

  Widget _buildNumberField({
    required TextEditingController controller,
    required String label,
    required String infoTitle,
    required String infoContent,
    required String hint,
    required bool allowDecimals,
    bool allowNegative = false,
  }) {
    return Row(
      children: [
        Expanded(
          flex: 2,
          child: _FieldLabel(
            label: label,
            onInfoTap: () => _showParameterInfo(infoTitle, infoContent),
          ),
        ),
        const SizedBox(width: AppSpacing.s),
        Expanded(
          flex: 3,
          child: _StyledTextField(
            controller: controller,
            errorText: _fieldErrors[controller],
            hintText: hint,
            keyboardType: TextInputType.numberWithOptions(
              decimal: allowDecimals,
              signed: allowNegative,
            ),
            inputFormatters: [
              if (allowDecimals)
                FilteringTextInputFormatter.allow(
                  allowNegative
                      ? RegExp(r'^-?\d*\.?\d*$')
                      : RegExp(r'^\d*\.?\d*$'),
                )
              else if (allowNegative)
                FilteringTextInputFormatter.allow(RegExp(r'^-?\d*$'))
              else
                FilteringTextInputFormatter.digitsOnly,
            ],
            onClear: () {
              controller.clear();
              setState(() {});
            },
            onChanged: (_) => setState(() {}),
          ),
        ),
      ],
    );
  }

  Widget _buildStopSequencesField() {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _FieldLabel(
          label: l10n.stopSequences,
          onInfoTap: () => _showParameterInfo(
            l10n.stopSequencesInfoTitle,
            l10n.stopSequencesInfoContent,
          ),
        ),
        const SizedBox(height: AppSpacing.s),
        _StyledTextField(
          controller: _stopSequencesController,
          hintText: l10n.stopSequencesHint,
          maxLines: 3,
          onChanged: (_) => setState(() {}),
        ),
      ],
    );
  }

  Future<void> _saveSettings() async {
    final l10n = AppLocalizations.of(context)!;

    if (_isSaving || !_validateFields(l10n)) return;

    // Parse all values
    final maxTokens = int.tryParse(_maxTokensController.text);
    final topP = double.tryParse(_topPController.text);
    final topK = int.tryParse(_topKController.text);
    final minP = double.tryParse(_minPController.text);
    final topA = double.tryParse(_topAController.text);
    final frequencyPenalty = double.tryParse(_frequencyPenaltyController.text);
    final presencePenalty = double.tryParse(_presencePenaltyController.text);
    final repetitionPenalty = double.tryParse(
      _repetitionPenaltyController.text,
    );
    final seed = int.tryParse(_seedController.text);
    final contextLimit =
        int.tryParse(_contextLimitController.text.trim()) ??
        ModelSettings.defaultContextMessageLimit;

    // Parse stop sequences (split by newlines, filter empty)
    final stopSequencesText = _stopSequencesController.text.trim();
    final stopSequences = stopSequencesText.isEmpty
        ? null
        : stopSequencesText
              .split('\n')
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty)
              .toList();

    final settings = ModelSettings(
      temperature: _temperature,
      maxTokens: maxTokens,
      reasoningEffort: _reasoningEffort,
      topP: topP,
      topK: topK,
      minP: minP,
      topA: topA,
      frequencyPenalty: frequencyPenalty,
      presencePenalty: presencePenalty,
      repetitionPenalty: repetitionPenalty,
      seed: seed,
      stopSequences: stopSequences,
      contextMessageLimit: contextLimit,
    );

    final overrides = {..._capabilityOverrides};
    final saved = await runGuardedAction<bool>(
      context,
      event: LogEvents.modelSettingsSaveFailed,
      within: InteractionBudgets.storage,
      setBusy: (busy) => setState(() => _isSaving = busy),
      failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
      action: () async {
        _checkFormOwner();
        await ref
            .read(modelSettingsProvider.notifier)
            .updateSettings(widget.model.uniqueKey, settings);
        _checkFormOwner();
        await ref
            .read(modelCapabilityOverridesProvider.notifier)
            .setUserOverrides(widget.model.uniqueKey, overrides, merge: true);
        _checkFormOwner();
        return true;
      },
    );
    if (saved != true || !mounted) return;
    AppFeedback.success(context, l10n.settingsSaved);
    Navigator.pop(context);
  }

  void _checkFormOwner() {
    if (ref.read(modelSettingsProvider.notifier).ownerToken != _settingsOwner ||
        ref.read(modelCapabilityOverridesProvider.notifier).ownerToken !=
            _capabilitiesOwner) {
      throw StateError('model_settings_form_owner_retired');
    }
  }

  bool _validateFields(AppLocalizations l10n) {
    _fieldErrors.clear();
    void check(
      TextEditingController controller, {
      bool integer = false,
      num? min,
      num? max,
    }) {
      final text = controller.text.trim();
      if (text.isEmpty) return;
      final value = integer ? int.tryParse(text) : double.tryParse(text);
      if (value == null ||
          !value.isFinite ||
          (min != null && value < min) ||
          (max != null && value > max)) {
        _fieldErrors[controller] = l10n.uiBlockInvalidNumber;
      }
    }

    check(_contextLimitController, integer: true, min: 0);
    if (widget.model.provider != ApiProviderType.chatGpt) {
      check(
        _maxTokensController,
        integer: true,
        min: 1,
        max: widget.model.contextLength == null
            ? null
            : widget.model.contextLength! -
                  (widget.model.provider == ApiProviderType.openRouter ? 1 : 0),
      );
      // The detailed OpenRouter parameter reference explicitly permits zero
      // for top-p, top-k (disabled) and repetition penalty.
      check(_topPController, min: 0, max: 1);
      check(_topKController, integer: true, min: 0);
      check(_minPController, min: 0, max: 1);
      check(_topAController, min: 0, max: 1);
      check(_frequencyPenaltyController, min: -2, max: 2);
      check(_presencePenaltyController, min: -2, max: 2);
      check(_repetitionPenaltyController, min: 0, max: 2);
      check(_seedController, integer: true);
    }
    setState(() {
      if (_fieldErrors.keys.any(
        (c) => c != _maxTokensController && c != _contextLimitController,
      )) {
        _showAdvanced = true;
      }
    });
    if (_fieldErrors.isEmpty) return true;
    final error = ArgumentError('model_settings_invalid_number');
    AppLogger.instance.event(
      LogEvents.modelSettingsValidationBlocked,
      fields: {
        'phase': LogValue.token('validation'),
        'count': LogValue.count(_fieldErrors.length),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.providerInvalidRequest),
      },
    );
    return false;
  }

  Widget _buildPresetsSection(AppLocalizations l10n) {
    final presets = ref.watch(modelPresetsProvider);

    Widget pill({
      required IconData icon,
      required String label,
      required VoidCallback? onTap,
    }) {
      return Interactive(
        style: InteractiveStyle.pill,
        enabled: onTap != null,
        onTap: onTap,
        semanticLabel: label,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                style: const TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return SizedBox(
      width: double.infinity,
      child: Wrap(
        alignment: WrapAlignment.spaceEvenly,
        spacing: AppSpacing.s,
        runSpacing: AppSpacing.s,
        children: [
          pill(
            icon: AppIcons.folderOpen,
            label: l10n.loadPreset,
            onTap: presets.isEmpty ? null : _showLoadPresetDialog,
          ),
          pill(
            icon: AppIcons.saveAlt,
            label: l10n.saveAsPreset,
            onTap: _showSavePresetDialog,
          ),
        ],
      ),
    );
  }

  void _showLoadPresetDialog() {
    final l10n = AppLocalizations.of(context)!;
    final presets = ref.read(modelPresetsProvider);

    showAppDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.loadPreset),
        content: SizedBox(
          width: double.maxFinite,
          child: presets.isEmpty
              ? Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    l10n.noPresets,
                    style: TextStyle(
                      color: Theme.of(
                        dialogContext,
                      ).colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              : ListView.builder(
                  shrinkWrap: true,
                  itemCount: presets.length,
                  itemBuilder: (ctx, index) {
                    final preset = presets[index];
                    return ListTile(
                      title: Text(preset.name),
                      subtitle: Text(
                        _getPresetSummary(preset),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: IconButton(
                        icon: const Icon(AppIcons.deleteOutline),
                        onPressed: () => _deletePreset(preset, dialogContext),
                      ),
                      onTap: () {
                        _loadPreset(preset);
                        Navigator.pop(dialogContext);
                      },
                    );
                  },
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(l10n.cancel),
          ),
        ],
      ),
    );
  }

  String _getPresetSummary(ModelPreset preset) {
    final parts = <String>[];
    if (preset.temperature != null) {
      parts.add('T: ${preset.temperature!.toStringAsFixed(1)}');
    }
    if (preset.maxTokens != null) {
      parts.add('Max: ${preset.maxTokens}');
    }
    if (preset.reasoningEffort != null) {
      parts.add('Thinking: ${preset.reasoningEffort}');
    }
    return parts.isEmpty
        ? AppLocalizations.of(context)!.presetDefaultSettings
        : parts.join(' • ');
  }

  void _loadPreset(ModelPreset preset) {
    final l10n = AppLocalizations.of(context)!;

    setState(() {
      if (preset.temperature != null) {
        _temperature = preset.temperature!;
      }
      if (preset.maxTokens != null) {
        _maxTokensController.text = preset.maxTokens.toString();
      }
      if (preset.reasoningEffort != null) {
        _reasoningEffort = preset.reasoningEffort;
      }
    });

    AppFeedback.success(context, l10n.presetLoaded);
  }

  void _deletePreset(ModelPreset preset, BuildContext dialogContext) {
    final l10n = AppLocalizations.of(context)!;

    showAppDialog(
      context: dialogContext,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.deletePreset),
        content: Text('${l10n.delete} "${preset.name}"?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () {
              ref.read(modelPresetsProvider.notifier).deletePreset(preset.id);
              Navigator.pop(ctx);
              // Also close the load dialog if it's empty now
              final remaining = ref.read(modelPresetsProvider);
              if (remaining.isEmpty) {
                Navigator.pop(dialogContext);
              }
              AppFeedback.success(context, l10n.presetDeleted);
            },
            child: Text(l10n.delete),
          ),
        ],
      ),
    );
  }

  void _showSavePresetDialog() {
    final l10n = AppLocalizations.of(context)!;
    final nameController = TextEditingController();
    var isSaving = false;

    showAppDialog(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: Text(l10n.saveAsPreset),
          content: TextField(
            controller: nameController,
            decoration: InputDecoration(
              labelText: l10n.presetName,
              hintText: l10n.myPresetHint,
              border: const OutlineInputBorder(),
            ),
            autofocus: true,
            textCapitalization: TextCapitalization.words,
          ),
          actions: [
            TextButton(
              onPressed: isSaving ? null : () => Navigator.pop(dialogContext),
              child: Text(l10n.cancel),
            ),
            TextButton(
              onPressed: isSaving
                  ? null
                  : () async {
                      if (isSaving) return;
                      final name = nameController.text.trim();
                      if (name.isEmpty) return;

                      final maxTokens = int.tryParse(_maxTokensController.text);
                      final saved = await runGuardedAction<bool>(
                        dialogContext,
                        event: LogEvents.modelPresetSaveFailed,
                        within: InteractionBudgets.storage,
                        setBusy: (busy) =>
                            setDialogState(() => isSaving = busy),
                        failureMessage: (l10n) =>
                            l10n.failedToSave(l10n.unknownError),
                        action: () async {
                          await ref
                              .read(modelPresetsProvider.notifier)
                              .addPreset(
                                name: name,
                                modelId: widget.model.uniqueKey,
                                temperature: _temperature,
                                maxTokens: maxTokens,
                                reasoningEffort: _reasoningEffort,
                              );
                          return true;
                        },
                      );

                      if (saved != true || !dialogContext.mounted || !mounted) {
                        return;
                      }
                      Navigator.pop(dialogContext);
                      AppFeedback.success(context, l10n.presetSaved);
                    },
              child: Text(l10n.save),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _resetToDefaults() async {
    if (_isSaving) return;
    final l10n = AppLocalizations.of(context)!;
    final saved = await runGuardedAction<bool>(
      context,
      event: LogEvents.modelSettingsSaveFailed,
      within: InteractionBudgets.storage,
      setBusy: (busy) => setState(() => _isSaving = busy),
      failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
      action: () async {
        _checkFormOwner();
        await ref
            .read(modelSettingsProvider.notifier)
            .resetToDefaults(widget.model.uniqueKey);
        _checkFormOwner();
        await ref
            .read(modelCapabilityOverridesProvider.notifier)
            .setUserOverrides(widget.model.uniqueKey, const {});
        _checkFormOwner();
        return true;
      },
    );
    if (saved != true || !mounted) return;
    setState(() {
      _capabilityOverrides.clear();
      _fieldErrors.clear();

      // Core
      _temperature = ModelSettings.getDefaultTemperature(widget.model.id);
      _maxTokensController.clear();
      _reasoningEffort = null;

      // Sampling
      _topPController.clear();
      _topKController.clear();
      _minPController.clear();
      _topAController.clear();

      // Penalties
      _frequencyPenaltyController.clear();
      _presencePenaltyController.clear();
      _repetitionPenaltyController.clear();

      // Context
      _contextLimitController.text = ModelSettings.defaultContextMessageLimit
          .toString();

      // Other
      _seedController.clear();
      _stopSequencesController.clear();

      // Collapse advanced section
      _showAdvanced = false;
    });
    AppFeedback.success(context, l10n.settingsResetToDefaults);
  }
}

/// Field label with an inline info-button for the parameter help dialog.
class _FieldLabel extends StatelessWidget {
  final String label;
  final VoidCallback onInfoTap;

  const _FieldLabel({required this.label, required this.onInfoTap});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Flexible(
          child: Text(
            label,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w500,
              color: context.chroma.textPrimary,
            ),
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(width: 2),
        Interactive(
          style: InteractiveStyle.iconGhost,
          onTap: onInfoTap,
          semanticLabel: label,
          child: Icon(
            AppIcons.infoOutline,
            size: 14,
            color: context.chroma.textTertiary,
          ),
        ),
      ],
    );
  }
}

/// Number / text field styled to match the redesign search field —
/// semantic surface, subtle border, accent focus ring + cursor, optional
/// inline clear button.
class _StyledTextField extends StatelessWidget {
  final TextEditingController controller;
  final String? hintText;
  final String? errorText;
  final TextInputType? keyboardType;
  final List<TextInputFormatter>? inputFormatters;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onClear;
  final int? maxLines;

  const _StyledTextField({
    required this.controller,
    this.hintText,
    this.errorText,
    this.keyboardType,
    this.inputFormatters,
    this.onChanged,
    this.onClear,
    this.maxLines = 1,
  });

  @override
  Widget build(BuildContext context) {
    final showClear = onClear != null && controller.text.isNotEmpty;
    return TextField(
      controller: controller,
      keyboardType: keyboardType,
      inputFormatters: inputFormatters,
      onChanged: onChanged,
      maxLines: maxLines,
      cursorColor: context.chroma.accent,
      style: TextStyle(
        fontFamily: AppTypography.fontFamily,
        fontSize: 14,
        color: context.chroma.textPrimary,
      ),
      decoration: InputDecoration(
        hintText: hintText,
        errorText: errorText,
        hintStyle: TextStyle(
          fontFamily: AppTypography.fontFamily,
          fontSize: 14,
          color: context.chroma.textTertiary,
        ),
        filled: true,
        fillColor: context.chroma.surface,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 12,
        ),
        suffixIcon: showClear
            ? Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Interactive(
                  style: InteractiveStyle.iconGhost,
                  onTap: onClear,
                  semanticLabel: AppLocalizations.of(context)!.clear,
                  child: Icon(
                    AppIcons.close,
                    size: 14,
                    color: context.chroma.textTertiary,
                  ),
                ),
              )
            : null,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: context.chroma.borderSubtle, width: 1),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: context.chroma.borderSubtle, width: 1),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: context.chroma.accent, width: 1),
        ),
      ),
    );
  }
}

/// Temperature preset pill — wraps Interactive(pill) to keep the active
/// state plumbing local.
class _TemperaturePresetButton extends StatelessWidget {
  final String label;
  final double value;
  final double currentValue;
  final VoidCallback onTap;

  const _TemperaturePresetButton({
    required this.label,
    required this.value,
    required this.currentValue,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isSelected = (currentValue - value).abs() < 0.01;
    return Interactive(
      style: InteractiveStyle.pill,
      active: isSelected,
      onTap: onTap,
      semanticLabel: label,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              label,
              style: const TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          const SizedBox(width: 6),
          Text(
            value.toStringAsFixed(1),
            style: AppTypography.mono.copyWith(
              fontSize: 11,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

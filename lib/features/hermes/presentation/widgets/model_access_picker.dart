// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../shared/utils/app_overlays.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../../../settings/presentation/widgets/helper_model_picker_sheet.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../settings/presentation/widgets/settings_row.dart';
import '../../../e2e/data/agent_credentials_provider.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../byoc/domain/model_access_choice.dart';
export '../../../byoc/domain/model_access_choice.dart' show ModelAccessKind;
import '../../../../shared/widgets/open_rail/kit/note.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../../shared/widgets/open_rail/kit/radio_card.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';

/// A model provider as stock Hermes names it. [id] is the Hermes provider id;
/// [name] is a brand and therefore not localized.
@immutable
class ModelProvider {
  const ModelProvider(this.id, this.name);

  final String id;
  final String name;

  @override
  bool operator ==(Object other) =>
      other is ModelProvider && other.id == id && other.name == name;

  @override
  int get hashCode => Object.hash(id, name);
}

/// The providers the app offers, in display order. The connector's provider
/// list filters these, so a Hermes that lacks one never shows it.
abstract final class ModelProviders {
  static const openRouter = ModelProvider('openrouter', 'OpenRouter');

  /// Sign-in with an existing subscription. Only providers whose sign-in
  /// the connector can run remotely (`agent_credentials_v1` `oauth_start`).
  static const subscriptions = <ModelProvider>[
    ModelProvider('openai-codex', 'ChatGPT'),
    ModelProvider('xai-oauth', 'SuperGrok'),
    ModelProvider('minimax-oauth', 'MiniMax'),
  ];

  /// API keys other than OpenRouter (`hermes auth add … --type api-key`).
  static const apiKeys = <ModelProvider>[
    ModelProvider('openai-api', 'OpenAI'),
    ModelProvider('anthropic', 'Anthropic'),
    ModelProvider('gemini', 'Google Gemini'),
    ModelProvider('xai', 'xAI'),
    ModelProvider('deepseek', 'DeepSeek'),
    ModelProvider('zai', 'Z.AI'),
    ModelProvider('kimi-coding', 'Kimi'),
    ModelProvider('minimax', 'MiniMax'),
    ModelProvider('alibaba', 'Qwen Cloud'),
  ];
}

/// The user's unsent choice. The pasted key lives only in [key] and is
/// handed over once by [takeKey], which clears it.
class ModelAccessDraft extends ChangeNotifier {
  ModelAccessDraft({
    required this.hasSavedOpenRouterKey,
    UnifiedModel? selectedModel,
  }) : _kind = hasSavedOpenRouterKey
           ? ModelAccessKind.savedOpenRouterKey
           : ModelAccessKind.openRouterKey {
    if (selectedModel?.provider == ApiProviderType.openRouter) {
      _model = selectedModel;
    }
    key.addListener(notifyListeners);
  }

  final bool hasSavedOpenRouterKey;
  final key = TextEditingController();

  ModelAccessKind _kind;
  UnifiedModel? _model;

  UnifiedModel? get model => _model;
  bool get usesOpenRouter => provider == ModelProviders.openRouter;
  String? get modelId => usesOpenRouter ? _model?.id : null;

  set model(UnifiedModel value) {
    if (value.provider != ApiProviderType.openRouter) return;
    _model = value;
    notifyListeners();
  }

  ModelProvider _subscription = ModelProviders.subscriptions.first;
  ModelProvider _apiKeyProvider = ModelProviders.apiKeys.first;

  ModelAccessKind get kind => _kind;
  ModelProvider get subscription => _subscription;
  ModelProvider get apiKeyProvider => _apiKeyProvider;

  /// The provider the agent will use once this draft is sent.
  ModelProvider get provider => switch (_kind) {
    ModelAccessKind.savedOpenRouterKey ||
    ModelAccessKind.openRouterKey => ModelProviders.openRouter,
    ModelAccessKind.subscription => _subscription,
    ModelAccessKind.apiKey => _apiKeyProvider,
  };

  bool get needsKey =>
      _kind == ModelAccessKind.openRouterKey || _kind == ModelAccessKind.apiKey;

  bool get complete =>
      (!needsKey || key.text.trim().isNotEmpty) &&
      (!usesOpenRouter || _model != null);

  set kind(ModelAccessKind value) {
    if (value == _kind) return;
    if (needsKey) key.clear();
    _kind = value;
    notifyListeners();
  }

  set subscription(ModelProvider value) {
    _subscription = value;
    notifyListeners();
  }

  set apiKeyProvider(ModelProvider value) {
    if (value == _apiKeyProvider) return;
    key.clear();
    _apiKeyProvider = value;
    notifyListeners();
  }

  String takeKey() {
    final value = key.text.trim();
    key.clear();
    return value;
  }

  @override
  void dispose() {
    key.removeListener(notifyListeners);
    key.clear();
    key.dispose();
    super.dispose();
  }
}

/// Choose how the user's Hermes gets a model: reuse the app's OpenRouter key,
/// paste one, sign in with a subscription, or paste another provider's key.
/// Never shown on Apple builds (see `agentSetupOfferedProvider`).
///
/// Open Rail: radio cards like the server-size step; the selected card's
/// inputs follow directly under it, so nothing irrelevant is on screen.
class ModelAccessPicker extends ConsumerWidget {
  const ModelAccessPicker({
    required this.draft,
    this.onGetKey,
    this.enabled = true,
    this.subscriptions = ModelProviders.subscriptions,
    this.apiKeys = ModelProviders.apiKeys,
    this.openRouterAvailable = true,
    super.key,
  });

  final ModelAccessDraft draft;

  /// Opens openrouter.ai.
  final VoidCallback? onGetKey;
  final bool enabled;
  final List<ModelProvider> subscriptions;
  final List<ModelProvider> apiKeys;
  final bool openRouterAvailable;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context)!;
    ref.listen(selectedModelProvider, (_, selected) {
      if (draft.model == null && selected != null) draft.model = selected;
    });
    return ListenableBuilder(
      listenable: draft,
      builder: (context, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            OpenRailNote(l.modelAccessIntro),
            if (openRouterAvailable && draft.hasSavedOpenRouterKey)
              _choice(
                ModelAccessKind.savedOpenRouterKey,
                l.modelAccessSavedOpenRouter,
                l.modelAccessSavedOpenRouterHint,
              ),
            if (openRouterAvailable)
              _choice(
                ModelAccessKind.openRouterKey,
                l.modelAccessOpenRouterKey,
                l.modelAccessOpenRouterKeyHint,
              ),
            if (draft.kind == ModelAccessKind.openRouterKey)
              _KeyEntry(
                draft: draft,
                label: l.modelAccessKeyLabel(ModelProviders.openRouter.name),
                enabled: enabled,
                link: onGetKey == null
                    ? null
                    : _GetKeyLink(onTap: onGetKey!, label: l.modelAccessGetKey),
              ),
            if (subscriptions.isNotEmpty)
              _choice(
                ModelAccessKind.subscription,
                l.modelAccessSubscription,
                l.modelAccessSubscriptionHint,
              ),
            if (draft.kind == ModelAccessKind.subscription)
              _Expansion(
                children: [
                  _ProviderPills(
                    providers: subscriptions,
                    selected: draft.subscription,
                    enabled: enabled,
                    keyPrefix: 'model-access-subscription',
                    onSelected: (p) => draft.subscription = p,
                  ),
                  const SizedBox(height: AppSpacing.s),
                  Text(
                    l.modelAccessSubscriptionNote,
                    style: AppTypography.note.copyWith(
                      color: context.chroma.textTertiary,
                    ),
                  ),
                ],
              ),
            if (apiKeys.isNotEmpty)
              _choice(
                ModelAccessKind.apiKey,
                l.modelAccessOtherKey,
                l.modelAccessOtherKeyHint,
              ),
            if (draft.kind == ModelAccessKind.apiKey) ...[
              _Expansion(
                children: [
                  _ProviderPills(
                    providers: apiKeys,
                    selected: draft.apiKeyProvider,
                    enabled: enabled,
                    keyPrefix: 'model-access-provider',
                    onSelected: (p) => draft.apiKeyProvider = p,
                  ),
                ],
              ),
              _KeyEntry(
                draft: draft,
                label: l.modelAccessKeyLabel(draft.apiKeyProvider.name),
                enabled: enabled,
              ),
            ],
            SettingsCard(
              children: [
                SettingsRow(
                  key: const ValueKey('model-access-model'),
                  icon: AppIcons.psychology,
                  title: l.model,
                  rightText: draft.usesOpenRouter
                      ? draft.model?.name ?? l.chooseModel
                      : l.modelAccessModelHermesDefault,
                  semanticLabel:
                      '${l.model}: ${draft.usesOpenRouter ? draft.model?.name ?? l.chooseModel : l.modelAccessModelHermesDefault}',
                  showChevron: draft.usesOpenRouter,
                  enabled: enabled,
                  onTap: enabled && draft.usesOpenRouter
                      ? () => _pickModel(context, ref)
                      : null,
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.m),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: AppCallout(
                key: const ValueKey('model-access-privacy'),
                tone: CalloutTone.info,
                icon: AppIcons.shield,
                message: l.modelAccessPrivacy,
              ),
            ),
          ],
        );
      },
    );
  }

  Future<void> _pickModel(BuildContext context, WidgetRef ref) async {
    final l = AppLocalizations.of(context)!;
    final diagnostic = ref.read(agentCredentialsDiagnosticProvider);
    final ownerContext = context;
    final elapsed = Stopwatch()..start();
    var selected = false;
    Object? selectionError;
    final requestId = newAgentCredentialsRequestId();
    diagnostic(
      LogEvents.apiAgentCredentialsStarted,
      fields: {
        'operation': LogValue.token('model_access_pick'),
        'requestId': LogValue.ref(LogRef.opaque(requestId)),
      },
    );
    final state = ref.read(modelsNotifierProvider);
    if (state.models.isEmpty && !state.isLoading) {
      // Catalog fetch owns its structured failure diagnostics.
      unawaited(ref.read(modelsNotifierProvider.notifier).fetchModels());
    }
    await showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => DraggableScrollableSheet(
        initialChildSize: 0.6,
        minChildSize: 0.3,
        maxChildSize: 0.9,
        expand: false,
        builder: (context, controller) => HelperModelPickerSheet(
          scrollController: controller,
          selectedModelKey: draft.model?.uniqueKey,
          title: l.chooseModel,
          hint: ModelProviders.openRouter.name,
          filterProvider: ApiProviderType.openRouter,
          onModelSelected: (key) {
            if (!ownerContext.mounted) return;
            final model = ref
                .read(modelsNotifierProvider)
                .models
                .where((m) => m.uniqueKey == key)
                .firstOrNull;
            if (model == null) {
              selectionError = StateError('Catalog selection unavailable');
              return;
            }
            draft.model = model;
            selected = true;
          },
        ),
      ),
    );
    diagnostic(
      selectionError != null
          ? LogEvents.apiAgentCredentialsFailed
          : selected
          ? LogEvents.apiAgentCredentialsOk
          : LogEvents.apiAgentCredentialsCancelled,
      fields: {
        'operation': LogValue.token('model_access_pick'),
        'requestId': LogValue.ref(LogRef.opaque(requestId)),
        'durationMs': LogValue.elapsed(elapsed.elapsed),
        if (selectionError != null) ...{
          'errorRuntimeType': LogValue.errorType(selectionError!),
          'errorCode': LogValue.errorCode(
            AppErrorCode.modelCatalogProviderErrors,
          ),
        },
      },
    );
  }

  Widget _choice(ModelAccessKind kind, String title, String subtitle) =>
      Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          AppSpacing.l,
          0,
          AppSpacing.l,
          AppSpacing.s,
        ),
        child: ExcludeFocus(
          excluding: !enabled,
          child: Semantics(
            enabled: enabled,
            child: IgnorePointer(
              ignoring: !enabled,
              child: RadioCard<ModelAccessKind>(
                key: ValueKey('model-access-${kind.name}'),
                value: kind,
                groupValue: draft.kind,
                title: title,
                subtitle: subtitle,
                onChanged: (value) {
                  if (enabled) draft.kind = value;
                },
              ),
            ),
          ),
        ),
      );
}

class _Expansion extends StatelessWidget {
  const _Expansion({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsetsDirectional.fromSTEB(
      AppSpacing.l,
      AppSpacing.xs,
      AppSpacing.l,
      AppSpacing.m,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    ),
  );
}

class _ProviderPills extends StatelessWidget {
  const _ProviderPills({
    required this.providers,
    required this.selected,
    required this.enabled,
    required this.keyPrefix,
    required this.onSelected,
  });

  final List<ModelProvider> providers;
  final ModelProvider selected;
  final bool enabled;
  final String keyPrefix;
  final ValueChanged<ModelProvider> onSelected;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: AppSpacing.s,
    runSpacing: AppSpacing.s,
    children: [
      for (final provider in providers)
        PillChip(
          key: ValueKey('$keyPrefix-${provider.id}'),
          label: provider.name,
          on: provider == selected,
          onTap: enabled ? () => onSelected(provider) : null,
        ),
    ],
  );
}

/// The themed 44-px form field, obscured, with no suggestions or learning.
class _KeyEntry extends StatelessWidget {
  const _KeyEntry({
    required this.draft,
    required this.label,
    required this.enabled,
    this.link,
  });

  final ModelAccessDraft draft;
  final String label;
  final bool enabled;
  final Widget? link;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsetsDirectional.fromSTEB(
      AppSpacing.l,
      AppSpacing.xs,
      AppSpacing.l,
      AppSpacing.m,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const ValueKey('model-access-key'),
          controller: draft.key,
          enabled: enabled,
          decoration: InputDecoration(labelText: label),
          obscureText: true,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          autofillHints: const [],
          textDirection: TextDirection.ltr,
          style: AppTypography.mono.copyWith(color: context.chroma.textPrimary),
        ),
        ?link,
      ],
    ),
  );
}

class _GetKeyLink extends StatelessWidget {
  const _GetKeyLink({required this.onTap, required this.label});

  final VoidCallback onTap;
  final String label;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: AppSpacing.xs),
    child: Align(
      alignment: AlignmentDirectional.centerStart,
      child: TextButton.icon(
        key: const ValueKey('model-access-get-key'),
        style: const ButtonStyle(visualDensity: VisualDensity.standard),
        onPressed: onTap,
        icon: const Icon(AppIcons.openInNew, size: 16),
        label: Text(label),
      ),
    ),
  );
}

/// Registry display names, with the connector's ID as a forward-compatible fallback.
ModelProvider modelProviderNamed(String id) =>
    [
      ModelProviders.openRouter,
      ...ModelProviders.subscriptions,
      ...ModelProviders.apiKeys,
    ].where((provider) => provider.id == id).firstOrNull ??
    ModelProvider(id, id);

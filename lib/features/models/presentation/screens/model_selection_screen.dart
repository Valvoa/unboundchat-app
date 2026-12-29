// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/layout_class.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/paywall_copy.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../chat/domain/engine_ref.dart';
import '../../../chat/presentation/providers/chat_engine_ports.dart';
import '../widgets/model_picker_agents.dart';
import '../providers/picker_agent_prefs.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/free_tier/free_tier_providers.dart';
import '../../../../services/storage/secure_storage_service.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/circular_icon_button.dart';
import '../../../../shared/widgets/app_canvas.dart';
import '../../../../shared/widgets/open_rail/open_corner.dart';
import '../../../../shared/widgets/open_rail/pixel_fx.dart';
import '../../../../shared/widgets/open_rail/pixel_fx_anchor.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../../shared/widgets/open_rail/kit/list_stagger.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../../settings/presentation/screens/api_key_setup_screen.dart';
import '../../data/providers/model_settings_provider.dart';
import '../../data/providers/model_capability_overrides_provider.dart';
import '../../data/repositories/model_repository.dart';
import '../../domain/cost_tier.dart';
import '../widgets/model_row.dart';
import '../widgets/model_settings_sheet.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

export '../../data/repositories/model_repository.dart'
    show recentModelsWithDataProvider;

/// Provider for favorite model keys (provider:id format).
final favoriteModelsProvider =
    NotifierProvider<FavoriteModelsNotifier, Set<String>>(
      FavoriteModelsNotifier.new,
    );

class FavoriteModelsNotifier extends Notifier<Set<String>> {
  static const _key = 'favorite_models_v2';
  late LocalDataIdentity _identity;
  Object? _buildToken;
  Completer<void>? _loadCompleter;
  bool _isResolved = false;

  @override
  Set<String> build() {
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    final loadCompleter = Completer<void>();
    _identity = identity;
    _buildToken = token;
    _loadCompleter = loadCompleter;
    _isResolved = false;
    ref.onDispose(() {
      if (identical(_buildToken, token)) _buildToken = null;
    });
    _load(identity, token, loadCompleter);
    return {};
  }

  bool get isResolved => _isResolved;

  Future<void> waitForResolution() async {
    if (_isResolved) return;
    await _loadCompleter?.future;
  }

  Future<void> _load(
    LocalDataIdentity identity,
    Object token,
    Completer<void> loadCompleter,
  ) async {
    try {
      final prefs = await ref.read(
        localDataSharedPreferencesProvider(identity),
      );
      final favorites =
          prefs.getStringList(localDataPreferenceKey(identity, _key)) ?? [];
      if (_identity != identity || !identical(_buildToken, token)) return;
      state = favorites.toSet();
      _isResolved = true;
      ref.invalidate(isFavoriteModelsResolvedProvider);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.modelFavoritesLoadDegraded,
        fields: {'errorRuntimeType': LogValue.errorType(error)},
        error: error,
      );
    } finally {
      if (!loadCompleter.isCompleted) loadCompleter.complete();
    }
  }

  Future<void> toggle(String modelKey) async {
    final identity = _identity;
    final token = _buildToken!;
    await waitForResolution();
    if (_identity != identity ||
        !identical(_buildToken, token) ||
        !_isResolved) {
      return;
    }
    final newState = Set<String>.from(state);
    if (newState.contains(modelKey)) {
      newState.remove(modelKey);
    } else {
      newState.add(modelKey);
    }
    state = newState;

    final prefs = await ref.read(localDataSharedPreferencesProvider(identity));
    await prefs.setStringList(
      localDataPreferenceKey(identity, _key),
      newState.toList(),
    );
  }

  bool isFavorite(String modelKey) => state.contains(modelKey);
}

final isFavoriteModelsResolvedProvider = Provider<bool>((ref) {
  ref.watch(favoriteModelsProvider);
  return ref.read(favoriteModelsProvider.notifier).isResolved;
});

/// Filter pill across the top of the model picker. Local UI state only.
enum _ModelFilter {
  all,
  hermes,
  favorites,
  vision,
  reasoning,
  free,
  zdr,
  tools,
  image,
  openRouter,
  openAi,
  google,
  selfHosted,
}

/// Screen for selecting AI models with search, filter pills and favorites.
class ModelSelectionScreen extends ConsumerStatefulWidget {
  final String? selectedModelKey;

  /// Chat callers accept either a UnifiedModel or a HermesEngine. Helper and
  /// persona pickers retain their model-only result contract.
  final bool includeAgents;

  const ModelSelectionScreen({
    super.key,
    this.selectedModelKey,
    this.includeAgents = false,
  });

  @override
  ConsumerState<ModelSelectionScreen> createState() =>
      _ModelSelectionScreenState();
}

class _ModelSelectionScreenState extends ConsumerState<ModelSelectionScreen> {
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();
  String _searchQuery = '';
  _ModelFilter _activeFilter = _ModelFilter.all;
  bool _revealOnOpen = true;
  Timer? _revealTimer;

  @override
  void initState() {
    super.initState();
    _searchFocus.addListener(_onFocusChanged);
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.modelPickerLoadStarted,
      fields: {
        'filter': LogValue.name(_activeFilter),
        'agents': LogValue.flag(widget.includeAgents),
      },
    );
    ref.listenManual<ModelsState>(modelsNotifierProvider, (previous, next) {
      if (next.isLoading) return;
      final error = next.error;
      if (next.failure == ModelCatalogFailure.missingApiKey) {
        AppLogger.instance.event(
          LogEvents.modelPickerLoadBlocked,
          fields: {
            'errorCode': LogValue.errorCode(next.failure!.errorCode),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
      } else if (error != null) {
        AppLogger.instance.event(
          // Only an explicitly reported provider failure has another owner.
          // Empty catalogs and notifier-supplied errors still need a report.
          next.failure == ModelCatalogFailure.providerErrors &&
                  next.providerErrorsReported
              ? LogEvents.modelCatalogLoadObserved
              : LogEvents.modelListLoadFailed,
          fields: {
            'reason': LogValue.token(
              next.failure?.name ?? 'catalog_failure_unclassified',
            ),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              next.failure?.errorCode ?? AppErrorCode.asyncReadFailed,
            ),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
          error: error,
        );
      } else {
        AppLogger.instance.event(
          LogEvents.modelPickerLoadOk,
          fields: {
            'count': LogValue.count(next.models.length),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
      }
    }, fireImmediately: true);
    Future.microtask(() {
      ref.read(modelsNotifierProvider.notifier).fetchModels();
    });
  }

  void _onFocusChanged() => setState(() {});

  @override
  void dispose() {
    _revealTimer?.cancel();
    _searchController.dispose();
    _searchFocus
      ..removeListener(_onFocusChanged)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(modelsNotifierProvider);
    final catalogModels = ref.watch(modelsProvider); // ZDR-filtered
    final freeRouteDisabled =
        ref.watch(freeTierOffWithAgentProvider).asData?.value == true;
    final models = freeRouteDisabled
        ? catalogModels
              .where((model) => model.provider != ApiProviderType.openRouter)
              .toList()
        : catalogModels;
    final favorites = ref.watch(favoriteModelsProvider);
    final l10n = AppLocalizations.of(context)!;

    final content = Column(
      children: [
        _SearchField(
          controller: _searchController,
          focusNode: _searchFocus,
          totalCount: models.length,
          searchAgents: _activeFilter == _ModelFilter.hermes,
          onChanged: (value) =>
              setState(() => _searchQuery = value.toLowerCase()),
          onClear: _searchQuery.isEmpty
              ? null
              : () {
                  _searchController.clear();
                  setState(() => _searchQuery = '');
                },
        ),
        _FilterPillRow(
          includeAgents: widget.includeAgents,
          active: _activeFilter,
          onChanged: (f) {
            AppLogger.instance.event(
              LogEvents.modelPickerFilterObserved,
              fields: {'filter': LogValue.name(f)},
            );
            setState(() => _activeFilter = f);
          },
        ),
        if (_activeFilter != _ModelFilter.hermes) ...[
          if (PaywallCopy.showPaidFeatureReminders) _CostLegend(),
          _FreeTierBanner(),
        ],
        Divider(height: 1, thickness: 1, color: context.chroma.borderSubtle),
        Expanded(
          child: _activeFilter == _ModelFilter.hermes
              ? ModelPickerAgents(
                  searchQuery: _searchQuery,
                  onSelected: (HermesEngine engine) =>
                      Navigator.pop(context, engine),
                )
              : _buildContent(state, models, favorites, l10n),
        ),
      ],
    );

    final hermes = _activeFilter == _ModelFilter.hermes;
    final loading = hermes
        ? ref.watch(chatEngineCatalogProvider).isLoading &&
              ref.watch(boundedChatEngineCatalogProvider).isLoading
        : state.isLoading;
    final refresh = loading
        ? null
        : () {
            if (hermes) {
              ref.invalidate(chatEngineCatalogProvider);
              ref.invalidate(boundedChatEngineCatalogProvider);
            } else {
              ref
                  .read(modelsNotifierProvider.notifier)
                  .fetchModels(forceRefresh: true);
            }
          };

    final split = AppLayoutClass.of(context).isSplit;
    if (split && ModalRoute.of(context)?.opaque == false) {
      final size = MediaQuery.sizeOf(context);
      return Material(
        color: Colors.transparent,
        child: Center(
          child: OpenCornerBox(
            background: context.chroma.surface,
            radius: AppRadius.l,
            child: SizedBox(
              width: size.width < 640 ? size.width - 32 : 640,
              height: size.height < 728 ? size.height - 48 : 680,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(
                      20,
                      12,
                      12,
                      8,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            l10n.chooseModel,
                            style: AppTypography.screenTitle.copyWith(
                              color: context.chroma.textPrimary,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: l10n.close,
                          onPressed: () => Navigator.maybePop(context),
                          icon: const Icon(AppIcons.close),
                        ),
                      ],
                    ),
                  ),
                  Expanded(child: content),
                ],
              ),
            ),
          ),
        ),
      );
    }
    if (split) {
      return SettingsScaffold(
        title: l10n.chooseModel,
        actions: [
          CircularIconButton(
            icon: AppIcons.refresh,
            tooltip: l10n.refresh,
            onPressed: refresh,
          ),
          const SizedBox(width: 4),
        ],
        child: content,
      );
    }

    return AppCanvas(
      tone: AppCanvasTone.atmospheric,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: PreferredSize(
          preferredSize: const Size.fromHeight(56),
          child: _TopBar(
            title: l10n.chooseModel,
            isLoading: loading,
            onBack: () => Navigator.maybePop(context),
            onRefresh: refresh,
          ),
        ),
        body: content,
      ),
    );
  }

  Widget _buildContent(
    ModelsState state,
    List<UnifiedModel> models,
    Set<String> favorites,
    AppLocalizations l10n,
  ) {
    final filteredAll = models
        .where((m) => _matchesSearch(m) && _matchesFilter(m, favorites))
        .toList();

    final recent = ref.watch(recentModelsWithDataProvider);
    final recentFiltered = recent
        .where((m) => _matchesSearch(m) && _matchesFilter(m, favorites))
        .where((m) => !favorites.contains(m.uniqueKey))
        .toList();

    final favoriteRows = filteredAll
        .where((m) => favorites.contains(m.uniqueKey))
        .toList();
    final recentKeys = recentFiltered.map((m) => m.uniqueKey).toSet();
    final allRows = filteredAll
        .where(
          (m) =>
              !favorites.contains(m.uniqueKey) &&
              !recentKeys.contains(m.uniqueKey),
        )
        .toList();

    // Agents sit beside models in All and Favorites.
    final agentsHere =
        widget.includeAgents &&
        (_activeFilter == _ModelFilter.all ||
            _activeFilter == _ModelFilter.favorites);
    final catalog = agentsHere
        ? ref.watch(chatEngineCatalogProvider).asData?.value
        : null;
    final agents = [
      for (final a in catalog?.agents ?? const <ChatAgentEngine>[])
        if (a.label.toLowerCase().contains(_searchQuery)) a,
    ];
    final favoriteAgentIds = ref.watch(pickerFavoriteAgentsProvider);
    final recentAgentIds = ref.watch(pickerRecentAgentsProvider);
    final favoriteAgents = [
      for (final a in agents)
        if (favoriteAgentIds.contains(a.engine.gatewayId)) a,
    ];
    final recentAgents = [
      if (_activeFilter == _ModelFilter.all)
        for (final id in recentAgentIds)
          for (final a in agents)
            if (a.engine.gatewayId == id && !favoriteAgentIds.contains(id)) a,
    ];
    final otherAgents = _activeFilter == _ModelFilter.all
        ? [
            for (final a in agents)
              if (!favoriteAgents.contains(a) && !recentAgents.contains(a)) a,
          ]
        : const <ChatAgentEngine>[];
    Widget agentRow(ChatAgentEngine a) => ModelPickerAgentRow(
      agent: a,
      enabled:
          catalog?.state == ChatEngineCatalogState.ready && a.canCreateDraft,
      onSelected: (engine) => Navigator.pop(context, engine),
    );

    final catalogStatus = models.isEmpty
        ? _buildCatalogStatus(state, l10n)
        : null;
    if (filteredAll.isEmpty &&
        recentFiltered.isEmpty &&
        favoriteAgents.isEmpty &&
        recentAgents.isEmpty &&
        otherAgents.isEmpty) {
      if (catalogStatus != null) return catalogStatus;
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              AppIcons.searchOff,
              size: 48,
              color: context.chroma.textDisabled,
            ),
            const SizedBox(height: AppSpacing.l),
            Text(
              _searchQuery.isNotEmpty
                  ? l10n.noModelsMatching(_searchQuery)
                  : l10n.noModelsAvailable,
              style: TextStyle(color: context.chroma.textTertiary),
            ),
          ],
        ),
      );
    }

    if (_revealTimer == null &&
        (favoriteRows.isNotEmpty ||
            recentFiltered.isNotEmpty ||
            allRows.isNotEmpty)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _revealTimer != null) return;
        _revealTimer = Timer(AppMotion.slow + AppMotion.stagger * 24, () {
          if (mounted) setState(() => _revealOnOpen = false);
        });
      });
    }

    // Keep the existing section order and reveal indices while constructing
    // model rows only when the viewport asks for them.
    final sections = [
      if (favoriteRows.isNotEmpty || favoriteAgents.isNotEmpty)
        (
          title: l10n.favorites,
          agents: favoriteAgents,
          models: favoriteRows,
          revealOffset: 0,
        ),
      if (recentFiltered.isNotEmpty || recentAgents.isNotEmpty)
        (
          title: l10n.modelSectionRecent,
          agents: recentAgents,
          models: recentFiltered,
          revealOffset: favoriteRows.length,
        ),
      if (otherAgents.isNotEmpty)
        (
          title: l10n.hermesAgents,
          agents: otherAgents,
          models: const <UnifiedModel>[],
          revealOffset: 0,
        ),
      if (allRows.isNotEmpty)
        (
          title: _searchQuery.isEmpty
              ? l10n.allModels(allRows.length)
              : l10n.results(allRows.length),
          agents: const <ChatAgentEngine>[],
          models: allRows,
          revealOffset: favoriteRows.length + recentFiltered.length,
        ),
    ];
    final rejectedKey = ApiProvider.values.where((provider) {
      if (!state.rejectedKeyProviders.contains(provider)) return false;
      final rejectedType = switch (provider) {
        ApiProvider.openRouter => ApiProviderType.openRouter,
        ApiProvider.openAi => ApiProviderType.openAi,
        ApiProvider.google => ApiProviderType.google,
      };
      return sections.any(
        (section) =>
            section.models.any((model) => model.provider != rejectedType),
      );
    }).firstOrNull;
    final settings = ref.watch(modelSettingsProvider.notifier);
    return RefreshIndicator(
      color: context.chroma.accent,
      backgroundColor: context.chroma.surface,
      onRefresh: () => ref
          .read(modelsNotifierProvider.notifier)
          .fetchModels(forceRefresh: true),
      child: ListView.builder(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewPaddingOf(context).bottom,
        ),
        itemCount: sections.fold<int>(
          1,
          (count, section) =>
              count + 1 + section.agents.length + section.models.length,
        ),
        itemBuilder: (context, index) {
          for (final section in sections) {
            if (index == 0) return _SectionHeader(title: section.title);
            index--;
            if (index < section.agents.length) {
              return agentRow(section.agents[index]);
            }
            index -= section.agents.length;
            if (index < section.models.length) {
              return StaggeredReveal(
                index: index + section.revealOffset,
                enabled: _revealOnOpen,
                child: _row(section.models[index], favorites, settings),
              );
            }
            index -= section.models.length;
          }
          return rejectedKey == null
              ? catalogStatus ?? const SizedBox(height: AppSpacing.l)
              : _rejectedKeyMessage(rejectedKey, l10n);
        },
      ),
    );
  }

  Widget? _buildCatalogStatus(ModelsState state, AppLocalizations l10n) {
    if (state.isLoading) {
      return Center(
        child: CircularProgressIndicator(color: context.chroma.accent),
      );
    }

    if (state.error != null) {
      // The models listener owns diagnostics; rendering can repeat on rebuilds.
      if (state.failure == ModelCatalogFailure.missingApiKey) {
        return Center(
          child: FilledButton.icon(
            onPressed: () => _openApiKeySetup(ApiProvider.openRouter),
            icon: const Icon(AppIcons.key),
            label: Text(l10n.setUpApiKey),
          ),
        );
      }
      final rejectedKey = state.rejectedKeyProvider;
      if (rejectedKey != null) {
        return _rejectedKeyMessage(rejectedKey, l10n);
      }
      if (state.freeTierAppRejected) {
        // The app's own credential, not the person's: never say "your key".
        return _catalogMessage(
          message: l10n.freeTierAppVerificationError,
          color: context.chroma.textSecondary,
          actions: [
            FilledButton.icon(
              onPressed: () => ref
                  .read(modelsNotifierProvider.notifier)
                  .fetchModels(forceRefresh: true),
              icon: const Icon(AppIcons.refresh),
              label: Text(l10n.retry),
            ),
            TextButton.icon(
              onPressed: () => _openApiKeySetup(ApiProvider.openRouter),
              icon: const Icon(AppIcons.key),
              label: Text(l10n.setUpApiKey),
            ),
          ],
        );
      }
      final freeTierRefused =
          state.failure == ModelCatalogFailure.freeTierRefused;
      final freeTierUnknown =
          freeTierRefused ||
          state.failure == ModelCatalogFailure.freeTierUnknown;
      if (freeTierUnknown) {
        // The retrying status chain can recover while this picker stays open.
        ref.listen(freeTierOpenRouterServiceProvider, (_, next) {
          if (next.isLoading) return;
          final availability = next.value?.availability;
          if (availability != null &&
              availability != FreeTierAvailability.unknown &&
              !ref.read(modelsNotifierProvider).isLoading) {
            ref.read(modelsNotifierProvider.notifier).fetchModels();
          }
        });
      }
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(AppSpacing.l),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                AppIcons.errorOutline,
                size: 48,
                color: freeTierUnknown
                    ? context.chroma.textSecondary
                    : context.chroma.danger,
              ),
              const SizedBox(height: AppSpacing.l),
              Text(
                freeTierRefused
                    ? l10n.freeTierClientLimitError
                    : freeTierUnknown
                    ? l10n.freeTierModelsUnavailable
                    : l10n.couldNotLoadThisSection,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: freeTierUnknown
                      ? context.chroma.textSecondary
                      : context.chroma.danger,
                ),
              ),
              const SizedBox(height: AppSpacing.l),
              FilledButton.icon(
                onPressed: () => ref
                    .read(modelsNotifierProvider.notifier)
                    .fetchModels(forceRefresh: true),
                icon: const Icon(AppIcons.refresh),
                label: Text(l10n.retry),
              ),
              if (freeTierUnknown) ...[
                const SizedBox(height: AppSpacing.s),
                TextButton.icon(
                  onPressed: () => _openApiKeySetup(ApiProvider.openRouter),
                  icon: const Icon(AppIcons.key),
                  label: Text(l10n.setUpApiKey),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return null;
  }

  Widget _rejectedKeyMessage(ApiProvider provider, AppLocalizations l10n) {
    // Retry also covers keys fixed outside the picker.
    return _catalogMessage(
      message: l10n.apiKeyRejectedByProvider(provider.displayName),
      color: context.chroma.danger,
      actions: [
        FilledButton.icon(
          onPressed: () => _openApiKeySetup(provider),
          icon: const Icon(AppIcons.key),
          label: Text(l10n.setUpApiKey),
        ),
        TextButton.icon(
          onPressed: () => ref
              .read(modelsNotifierProvider.notifier)
              .fetchModels(forceRefresh: true),
          icon: const Icon(AppIcons.refresh),
          label: Text(l10n.retry),
        ),
      ],
    );
  }

  /// The catalog status column: an announced message above its actions.
  Widget _catalogMessage({
    required String message,
    required Color color,
    required List<Widget> actions,
  }) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(AppSpacing.l),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(AppIcons.errorOutline, size: 48, color: color),
            const SizedBox(height: AppSpacing.l),
            Semantics(
              liveRegion: true,
              child: Text(
                message,
                textAlign: TextAlign.center,
                style: Theme.of(
                  context,
                ).textTheme.bodyMedium?.copyWith(color: color),
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            for (final (index, action) in actions.indexed) ...[
              if (index > 0) const SizedBox(height: AppSpacing.s),
              action,
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _openApiKeySetup(ApiProvider provider) async {
    final result = await Navigator.of(context).push<bool>(
      platformPageRoute(builder: (_) => ApiKeySetupScreen(provider: provider)),
    );
    if (result != null && mounted) {
      await ref
          .read(modelsNotifierProvider.notifier)
          .fetchModels(forceRefresh: true);
    }
  }

  bool _matchesSearch(UnifiedModel m) {
    if (_searchQuery.isEmpty) return true;
    return m.name.toLowerCase().contains(_searchQuery) ||
        m.id.toLowerCase().contains(_searchQuery);
  }

  bool _matchesFilter(UnifiedModel m, Set<String> favorites) {
    switch (_activeFilter) {
      case _ModelFilter.all:
        return true;
      case _ModelFilter.hermes:
        return false;
      case _ModelFilter.favorites:
        return favorites.contains(m.uniqueKey);
      case _ModelFilter.vision:
        return m.supportsVision;
      case _ModelFilter.reasoning:
        return m.supportsReasoning;
      case _ModelFilter.free:
        return m.id.toLowerCase().contains(':free');
      case _ModelFilter.zdr:
        return m.supportsZdr;
      case _ModelFilter.tools:
        return m.supportsTools;
      case _ModelFilter.image:
        return m.supportsImageGeneration;
      case _ModelFilter.openRouter:
        return m.provider == ApiProviderType.openRouter;
      case _ModelFilter.openAi:
        return m.provider == ApiProviderType.openAi;
      case _ModelFilter.google:
        return m.provider == ApiProviderType.google;
      case _ModelFilter.selfHosted:
        return m.provider == ApiProviderType.selfHosted;
    }
  }

  Widget _row(
    UnifiedModel model,
    Set<String> favorites,
    ModelSettingsNotifier settings,
  ) {
    final isSelected = model.uniqueKey == widget.selectedModelKey;
    final isFavorite = favorites.contains(model.uniqueKey);
    final hasCustomSettings = settings.hasCustomSettings(model.uniqueKey);

    return ModelRow(
      key: ValueKey(model.uniqueKey),
      model: model,
      isSelected: isSelected,
      isFavorite: isFavorite,
      hasCustomSettings: hasCustomSettings,
      onTap: (rect) {
        PixelFx.trailToAnchor(
          context,
          rect,
          PixelFxAnchorId.modelPill,
          delay: AppLayoutClass.of(context).isSplit
              ? AppMotionFx.modelTrailDelaySplit
              : AppMotionFx.modelTrailDelayPhone,
          spec: PixelTrail.modelPill,
        );
        Navigator.pop(context, model);
      },
      onToggleFavorite: () =>
          ref.read(favoriteModelsProvider.notifier).toggle(model.uniqueKey),
      onOpenSettings: () => _showModelSettings(model),
    );
  }

  Future<void> _showModelSettings(UnifiedModel model) async {
    final settings = ref.read(modelSettingsProvider.notifier);
    final owner = settings.ownerToken;
    final capabilities = ref.read(modelCapabilityOverridesProvider.notifier);
    // The form snapshots both stores. Their loaders own failure diagnostics;
    // a failed or retired load must never initialize an editable empty form.
    await Future.wait([
      settings.waitForResolution(),
      capabilities.waitForResolution(),
    ]);
    if (!mounted ||
        settings.ownerToken != owner ||
        !settings.isResolved ||
        !capabilities.isResolved) {
      return;
    }
    if (PlatformUI.isDesktop) {
      await Navigator.push(
        context,
        platformPageRoute(builder: (_) => ModelSettingsScreen(model: model)),
      );
      return;
    }
    await showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => ModelSettingsSheet(model: model),
    );
  }
}

// ===================== Top bar =====================

class _TopBar extends StatelessWidget {
  final String title;
  final bool isLoading;
  final VoidCallback? onBack;
  final VoidCallback? onRefresh;

  const _TopBar({
    required this.title,
    required this.isLoading,
    required this.onBack,
    required this.onRefresh,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SafeArea(
      bottom: false,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: context.chroma.chrome,
          border: Border(
            bottom: BorderSide(color: context.chroma.borderSubtle, width: 1),
          ),
        ),
        child: SizedBox(
          height: 56,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 12, 6),
            child: Row(
              children: [
                Interactive(
                  style: InteractiveStyle.iconGhost,
                  onTap: onBack,
                  semanticLabel: l10n.back,
                  child: const Icon(AppIcons.arrowBack, size: 20),
                ),
                const SizedBox(width: AppSpacing.xs),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: context.chroma.textPrimary,
                    ),
                  ),
                ),
                Interactive(
                  style: InteractiveStyle.iconGhost,
                  onTap: onRefresh,
                  semanticLabel: l10n.refresh,
                  child: isLoading
                      ? SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: context.chroma.textSecondary,
                          ),
                        )
                      : const Icon(AppIcons.refresh, size: 20),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ===================== Search field =====================

class _SearchField extends StatelessWidget {
  final TextEditingController controller;
  final FocusNode focusNode;
  final int totalCount;
  final bool searchAgents;
  final ValueChanged<String> onChanged;
  final VoidCallback? onClear;

  const _SearchField({
    required this.controller,
    required this.focusNode,
    required this.totalCount,
    required this.searchAgents,
    required this.onChanged,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final focused = focusNode.hasFocus;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.l,
        AppSpacing.s,
        AppSpacing.l,
        AppSpacing.xs,
      ),
      child: AnimatedContainer(
        duration: AppMotion.accessible(context, AppMotion.med),
        curve: AppMotion.easeOut,
        height: PlatformUI.isDesktop ? 40 : 44,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: context.chroma.surface,
          borderRadius: BorderRadius.circular(12),
        ),
        foregroundDecoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: focused
                ? context.chroma.accent
                : context.chroma.borderSubtle,
            width: 1,
          ),
        ),
        child: Row(
          children: [
            Icon(AppIcons.search, size: 18, color: context.chroma.textTertiary),
            const SizedBox(width: 10),
            Expanded(
              child: Theme(
                data: Theme.of(
                  context,
                ).copyWith(visualDensity: VisualDensity.standard),
                child: TextField(
                  controller: controller,
                  focusNode: focusNode,
                  onChanged: onChanged,
                  cursorColor: context.chroma.accent,
                  expands: true,
                  minLines: null,
                  maxLines: null,
                  textAlignVertical: TextAlignVertical.center,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 14,
                    color: context.chroma.textPrimary,
                  ),
                  decoration: InputDecoration(
                    isDense: true,
                    contentPadding: EdgeInsets.zero,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    errorBorder: InputBorder.none,
                    focusedErrorBorder: InputBorder.none,
                    filled: false,
                    fillColor: Colors.transparent,
                    hintText: searchAgents
                        ? l10n.search
                        : totalCount > 0
                        ? l10n.searchModelsCount(totalCount)
                        : l10n.searchModels,
                    hintStyle: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 14,
                      color: context.chroma.textTertiary,
                    ),
                  ),
                ),
              ),
            ),
            if (onClear != null)
              Interactive(
                style: InteractiveStyle.iconGhost,
                onTap: onClear,
                semanticLabel: l10n.clear,
                child: Icon(
                  AppIcons.close,
                  size: 16,
                  color: context.chroma.textTertiary,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// ===================== Filter pill row =====================

class _FilterPillRow extends StatelessWidget {
  final bool includeAgents;
  final _ModelFilter active;
  final ValueChanged<_ModelFilter> onChanged;

  const _FilterPillRow({
    required this.active,
    required this.onChanged,
    required this.includeAgents,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final pills = <(_ModelFilter, String, IconData?)>[
      (_ModelFilter.all, l10n.modelFilterAll, null),
      if (includeAgents)
        (_ModelFilter.hermes, l10n.hermesAgents, AppIcons.server),
      (_ModelFilter.favorites, l10n.modelFilterFavorites, AppIcons.star),
      (_ModelFilter.vision, l10n.modelFilterVision, AppIcons.visibility),
      (_ModelFilter.reasoning, l10n.modelFilterReasoning, AppIcons.brain),
      (_ModelFilter.free, l10n.modelFilterFree, AppIcons.cardGiftcard),
      (_ModelFilter.zdr, l10n.modelFilterZdr, AppIcons.shield),
      (_ModelFilter.tools, l10n.modelCapabilityTools, AppIcons.buildOutlined),
      (_ModelFilter.image, l10n.modelCapabilityImages, AppIcons.image),
      (
        _ModelFilter.openRouter,
        ApiProviderType.openRouter.displayName,
        AppIcons.router,
      ),
      (
        _ModelFilter.openAi,
        ApiProviderType.openAi.displayName,
        AppIcons.sparkles,
      ),
      (
        _ModelFilter.google,
        ApiProviderType.google.displayName,
        AppIcons.language,
      ),
      (_ModelFilter.selfHosted, l10n.selfHostedModels, AppIcons.server),
    ];

    return SizedBox(
      height: 52,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsetsDirectional.symmetric(
          horizontal: AppSpacing.l,
        ),
        itemCount: pills.length,
        separatorBuilder: (_, _) => const SizedBox(width: AppSpacing.s),
        itemBuilder: (_, i) {
          final (filter, label, icon) = pills[i];
          return Center(
            child: PillChip(
              label: label,
              icon: icon,
              on: active == filter,
              onTap: () => onChanged(filter),
            ),
          );
        },
      ),
    );
  }
}

class _CostLegend extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final tiers = <(CostTier, String)>[
      (CostTier.free, l10n.modelCostTierFree),
      (CostTier.budget, l10n.modelCostTierBudget),
      (CostTier.low, l10n.modelCostTierLow),
      (CostTier.mid, l10n.modelCostTierMid),
      (CostTier.high, l10n.modelCostTierHigh),
      (CostTier.premium, l10n.modelCostTierPremium),
      (CostTier.unknown, l10n.modelCostTierPending),
    ];
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        0,
        AppSpacing.l,
        AppSpacing.s,
      ),
      child: Wrap(
        spacing: 10,
        runSpacing: 6,
        children: [
          for (final (tier, label) in tiers)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: ModelRow.tierColor(context, tier),
                    borderRadius: BorderRadius.circular(AppRadius.xs / 2),
                  ),
                  child: const SizedBox.square(dimension: 8),
                ),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: AppTypography.supporting.copyWith(
                    fontSize: 11,
                    color: context.chroma.textTertiary,
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

// ===================== Free-tier banner =====================

class _FreeTierBanner extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final freeTierAsync = ref.watch(freeTierQuotaPresentationProvider);
    return freeTierAsync.view(
      data: (mayPresentQuota) {
        if (!mayPresentQuota) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            0,
            AppSpacing.l,
            AppSpacing.s,
          ),
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.m,
              vertical: AppSpacing.s,
            ),
            decoration: BoxDecoration(
              color: context.chroma.accentContainer,
              border: Border.all(color: context.chroma.accentBorder, width: 1),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              children: [
                Icon(
                  AppIcons.infoOutline,
                  size: 16,
                  color: context.chroma.accent,
                ),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Text(
                    l10n.freeTierModelsInfo,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 12,
                      color: context.chroma.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
      loading: () => const SizedBox.shrink(),
      event: LogEvents.modelQuotaNoticeLoadFailed,
      fields: {'section': LogValue.token('model_free_tier_notice')},
      invisibleBecause: 'informational_notice_catalog_reports_its_own_failure',
    );
  }
}

// ===================== Section header =====================

class _SectionHeader extends StatelessWidget {
  final String title;
  const _SectionHeader({required this.title});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.l,
        18,
        AppSpacing.l,
        AppSpacing.s,
      ),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: Text(
          title.toUpperCase(),
          style: AppTypography.mono.copyWith(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: context.chroma.textTertiary,
            letterSpacing: 0.88,
          ),
        ),
      ),
    );
  }
}

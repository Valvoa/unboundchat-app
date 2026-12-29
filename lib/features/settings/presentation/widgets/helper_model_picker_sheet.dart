// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../../../models/presentation/widgets/model_row.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Reusable bottom-sheet model picker for helper model selection
/// (chat naming, audio transcription, audio playback).
class HelperModelPickerSheet extends ConsumerStatefulWidget {
  final ScrollController scrollController;
  final String? selectedModelKey;
  final String title;
  final String hint;
  final ApiProviderType? filterProvider;
  final bool filterAudioCapable;
  final bool filterAudioOutput;
  final ValueChanged<String> onModelSelected;

  const HelperModelPickerSheet({
    super.key,
    required this.scrollController,
    required this.selectedModelKey,
    required this.title,
    required this.hint,
    this.filterProvider,
    this.filterAudioCapable = false,
    this.filterAudioOutput = false,
    required this.onModelSelected,
  });

  @override
  ConsumerState<HelperModelPickerSheet> createState() =>
      _HelperModelPickerSheetState();
}

class _HelperModelPickerSheetState
    extends ConsumerState<HelperModelPickerSheet> {
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();
  String _searchQuery = '';

  @override
  void initState() {
    super.initState();
    _searchFocus.addListener(_onFocusChanged);
  }

  void _onFocusChanged() => setState(() {});

  @override
  void dispose() {
    _searchController.dispose();
    _searchFocus
      ..removeListener(_onFocusChanged)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(modelsNotifierProvider);
    final l10n = AppLocalizations.of(context)!;

    var models = state.models;
    if (widget.filterProvider case final provider?) {
      models = models.where((m) => m.provider == provider).toList();
    }

    if (widget.filterAudioCapable) {
      models = models
          .where(
            (m) => isAudioTranscriptionEligible(
              provider: m.provider,
              modelId: m.id,
              supportsAudio: m.supportsAudio,
            ),
          )
          .toList();
    }
    if (widget.filterAudioOutput) {
      models = models.where((m) => m.supportsAudioOutput).toList();
    }

    final filteredModels = _searchQuery.isEmpty
        ? models
        : models.where((m) {
            final q = _searchQuery.toLowerCase();
            return m.name.toLowerCase().contains(q) ||
                m.id.toLowerCase().contains(q) ||
                m.provider.displayName.toLowerCase().contains(q);
          }).toList();

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.l,
            AppSpacing.l,
            AppSpacing.xs,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  widget.title,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: context.chroma.textPrimary,
                  ),
                ),
              ),
              if (state.isLoading)
                SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: context.chroma.accent,
                  ),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            0,
            AppSpacing.l,
            AppSpacing.s,
          ),
          child: Text(
            widget.hint,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 12,
              color: context.chroma.textTertiary,
            ),
          ),
        ),
        if (widget.filterAudioCapable || widget.filterAudioOutput)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              0,
              AppSpacing.l,
              AppSpacing.s,
            ),
            child: Row(
              children: [
                Icon(
                  AppIcons.infoOutline,
                  size: 14,
                  color: context.chroma.accent,
                ),
                const SizedBox(width: AppSpacing.xs),
                Text(
                  widget.filterAudioOutput
                      ? l10n.audioOutputCapableOnly
                      : l10n.audioCapableOnly,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12,
                    color: context.chroma.accent,
                  ),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.s,
            AppSpacing.l,
            AppSpacing.s,
          ),
          child: _SheetSearchField(
            controller: _searchController,
            focusNode: _searchFocus,
            totalCount: models.length,
            onChanged: (v) => setState(() => _searchQuery = v),
            onClear: _searchQuery.isEmpty
                ? null
                : () {
                    _searchController.clear();
                    setState(() => _searchQuery = '');
                  },
          ),
        ),
        Divider(height: 1, color: context.chroma.borderSubtle),
        Expanded(
          child: models.isEmpty
              ? Center(
                  child: state.isLoading
                      ? CircularProgressIndicator(color: context.chroma.accent)
                      : Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Text(
                              l10n.noModelsAvailable,
                              style: TextStyle(
                                color: context.chroma.textTertiary,
                              ),
                            ),
                            const SizedBox(height: AppSpacing.s),
                            TextButton(
                              onPressed: () => ref
                                  .read(modelsNotifierProvider.notifier)
                                  .fetchModels(forceRefresh: true),
                              child: Text(l10n.refresh),
                            ),
                          ],
                        ),
                )
              : filteredModels.isEmpty
              ? Center(
                  child: Text(
                    l10n.noModelsMatching(_searchQuery),
                    style: TextStyle(color: context.chroma.textTertiary),
                  ),
                )
              : ListView.builder(
                  controller: widget.scrollController,
                  itemCount: filteredModels.length,
                  itemBuilder: (_, i) {
                    final m = filteredModels[i];
                    return ModelRow(
                      key: ValueKey(m.uniqueKey),
                      model: m,
                      isSelected: m.uniqueKey == widget.selectedModelKey,
                      isFavorite: false,
                      hasCustomSettings: false,
                      showTags: false,
                      showActions: false,
                      onTap: (_) {
                        widget.onModelSelected(m.uniqueKey);
                        Navigator.pop(context);
                      },
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _SheetSearchField extends StatelessWidget {
  final TextEditingController controller;
  final FocusNode focusNode;
  final int totalCount;
  final ValueChanged<String> onChanged;
  final VoidCallback? onClear;

  const _SheetSearchField({
    required this.controller,
    required this.focusNode,
    required this.totalCount,
    required this.onChanged,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final focused = focusNode.hasFocus;
    return AnimatedContainer(
      duration: AppMotion.accessible(context, AppMotion.med),
      curve: AppMotion.easeOut,
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: focused ? context.chroma.accent : context.chroma.borderSubtle,
          width: 1,
        ),
      ),
      child: Row(
        children: [
          Icon(AppIcons.search, size: 18, color: context.chroma.textTertiary),
          const SizedBox(width: 10),
          Expanded(
            child: TextField(
              controller: controller,
              focusNode: focusNode,
              onChanged: onChanged,
              cursorColor: context.chroma.accent,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 14,
                color: context.chroma.textPrimary,
              ),
              decoration: InputDecoration(
                isCollapsed: true,
                contentPadding: EdgeInsets.zero,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                errorBorder: InputBorder.none,
                focusedErrorBorder: InputBorder.none,
                filled: false,
                fillColor: Colors.transparent,
                hintText: totalCount > 0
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
    );
  }
}

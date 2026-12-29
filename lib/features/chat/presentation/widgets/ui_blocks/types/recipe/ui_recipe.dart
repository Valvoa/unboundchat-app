// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:unboundchat/shared/widgets/linear_markdown_components.dart'
    show MarkdownListMarker;
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../../../../../domain/ui_blocks/types/recipe/recipe.dart';

import 'package:unboundchat/l10n/app_localizations.dart';

/// Scaling always starts from the recipe's original portions and quantities.
class UiRecipe extends StatefulWidget {
  const UiRecipe({
    super.key,
    required this.block,
    this.initialState = const {},
    this.onChanged,
    this.enabled = true,
  });
  final UiRecipeBlock block;
  final Map<String, dynamic> initialState;
  final ValueChanged<Map<String, dynamic>?>? onChanged;
  final bool enabled;
  @override
  State<UiRecipe> createState() => _UiRecipeState();
}

class _UiRecipeState extends State<UiRecipe> {
  late int _servings =
      restoreUiRecipe(widget.block, widget.initialState)['servings'] as int? ??
      widget.block.servings;
  void _set(int value) => setState(() {
    _servings = value;
    widget.onChanged?.call({'servings': value});
  });
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    return UiBlockShell(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Keep the time with its title; the shell's string-only header cannot
          // hold this two-line label beside a control.
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(
              UiBlockShell.horizontalInset,
              AppSpacing.m,
              UiBlockShell.horizontalInset,
              AppSpacing.s,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (widget.block.title != null)
                        Semantics(
                          header: true,
                          child: Text(
                            widget.block.title!,
                            style: AppTypography.rowTitle.copyWith(
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                      if (widget.block.time != null) ...[
                        const SizedBox(height: AppSpacing.xs),
                        Text(
                          widget.block.time!,
                          style: AppTypography.tagMono.copyWith(
                            letterSpacing: .8,
                            color: c.textTertiary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: AppSpacing.s),
                _stepper(context, l10n),
              ],
            ),
          ),
          for (var i = 0; i < widget.block.ingredients.length; i++) ...[
            Divider(height: 1, color: c.borderSubtle),
            _ingredient(widget.block.ingredients[i], i),
          ],
          Padding(
            padding: UiBlockShell.contentPadding,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < widget.block.steps.length; i++)
                  Padding(
                    padding: EdgeInsetsDirectional.only(
                      bottom: i < widget.block.steps.length - 1
                          ? AppSpacing.s
                          : 0,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsetsDirectional.only(top: 1),
                          // Match Markdown: the fixed plate keeps its number unscaled.
                          child: MediaQuery.withNoTextScaling(
                            child: MarkdownListMarker(number: '${i + 1}'),
                          ),
                        ),
                        const SizedBox(width: AppSpacing.s),
                        Expanded(
                          child: Text(
                            widget.block.steps[i],
                            style: AppTypography.settingsTitle.copyWith(
                              color: c.textPrimary,
                              fontWeight: FontWeight.w400,
                              height: AppTypography.heightBody,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _ingredient(UiIngredient ingredient, int index) {
    final c = context.chroma;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.s),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            key: ValueKey('recipe-qty-$index'),
            width: UiBlockShell.horizontalInset * 5,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s),
              child: Text(
                '${ingredient.scaledQuantity(_servings, widget.block.servings)}${ingredient.unit == null || ingredient.unit!.isEmpty ? '' : ' ${ingredient.unit}'}',
                textAlign: TextAlign.end,
                style: AppTypography.keyMono.copyWith(
                  fontWeight: FontWeight.w600,
                  color: c.accentInk,
                ),
              ),
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsetsDirectional.only(
                start: UiBlockShell.horizontalInset,
                end: UiBlockShell.horizontalInset,
              ),
              child: Text(
                ingredient.name,
                style: AppTypography.settingsTitle.copyWith(
                  fontWeight: FontWeight.w400,
                  color: c.textPrimary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _stepper(BuildContext context, AppLocalizations l10n) {
    final c = context.chroma;
    // Keep the visible pill small, while both buttons retain a 44px hit area.
    final pillHeight = math.max(
      AppSpacing.xl + AppSpacing.xs + 2,
      MediaQuery.textScalerOf(context).scale(AppTypography.keyMono.fontSize!) +
          AppSpacing.s +
          2,
    );
    return Semantics(
      label: '${l10n.uiRecipeServings}: $_servings',
      child: SizedBox(
        width:
            AppLayout.hitTarget * 2 +
            AppSpacing.xxl *
                math.max(
                  1,
                  MediaQuery.textScalerOf(
                        context,
                      ).scale(AppTypography.keyMono.fontSize!) /
                      AppTypography.keyMono.fontSize!,
                ),
        height: math.max(AppLayout.hitTarget, pillHeight),
        child: Stack(
          alignment: Alignment.center,
          children: [
            Container(
              key: const ValueKey('recipe-servings-pill'),
              height: pillHeight,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppRadius.tile),
                border: Border.all(color: c.borderSubtle),
              ),
            ),
            Row(
              children: [
                IconButton(
                  key: const ValueKey('servings-minus'),
                  tooltip:
                      '${l10n.runtimeHubOperationRemove}: ${l10n.uiRecipeServings}',
                  constraints: const BoxConstraints.tightFor(
                    width: AppLayout.hitTarget,
                    height: AppLayout.hitTarget,
                  ),
                  padding: EdgeInsets.zero,
                  iconSize: AppSpacing.l,
                  color: c.textSecondary,
                  onPressed: !widget.enabled || _servings <= 1
                      ? null
                      : () => _set(_servings - 1),
                  icon: const Icon(Icons.remove),
                ),
                Expanded(
                  child: Container(
                    height: pillHeight,
                    alignment: Alignment.center,
                    color: c.surfaceRaised,
                    child: Text(
                      '$_servings',
                      style: AppTypography.keyMono.copyWith(
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                        height: 1,
                      ),
                    ),
                  ),
                ),
                IconButton(
                  key: const ValueKey('servings-plus'),
                  tooltip:
                      '${l10n.runtimeHubOperationAdd}: ${l10n.uiRecipeServings}',
                  constraints: const BoxConstraints.tightFor(
                    width: AppLayout.hitTarget,
                    height: AppLayout.hitTarget,
                  ),
                  padding: EdgeInsets.zero,
                  iconSize: AppSpacing.l,
                  color: c.textSecondary,
                  onPressed: !widget.enabled || _servings >= 100
                      ? null
                      : () => _set(_servings + 1),
                  icon: const Icon(Icons.add),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

Widget buildUiBlock(UiBlockRenderArgs args) => UiRecipe(
  block: args.block as UiRecipeBlock,
  initialState: args.initialState,
  onChanged: args.onChanged,
  enabled: args.enabled,
);

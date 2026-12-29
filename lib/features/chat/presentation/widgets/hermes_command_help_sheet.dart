// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'chat_input/composer_pills.dart';
import 'chat_input/composer_action_target.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../hermes/hermes_command_catalog.dart';

enum HermesCommandInsertionResult { inserted, draftMustBeEmpty, stale }

/// Opens the static, insertion-only Hermes command reference.
class HermesCommandHelpButton extends StatelessWidget {
  const HermesCommandHelpButton({
    super.key,
    required this.onInsert,
    this.onCurrentSheetInsert,
  });

  final HermesCommandInsertionResult Function(HermesCommandSpec command)
  onInsert;
  final HermesCommandInsertionResult Function(HermesCommandSpec command)?
  onCurrentSheetInsert;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    void showCommands() {
      showAppSheet<void>(
        context: context,
        isScrollControlled: true,
        showGrabHandle: true,
        constraints: BoxConstraints(
          maxWidth: AppLayout.dialogWidth,
          maxHeight: MediaQuery.sizeOf(context).height * .7,
        ),
        builder: (_) =>
            HermesCommandHelpSheet(onInsert: onCurrentSheetInsert ?? onInsert),
      );
    }

    return ComposerActionTarget(
      key: const ValueKey('hermes-command-help-button'),
      onActivate: showCommands,
      child: Tooltip(
        message: l10n.hermesCommands,
        child: PillIconButton(
          icon: AppIcons.helpOutline,
          semanticLabel: l10n.hermesCommands,
          onPressed: showCommands,
        ),
      ),
    );
  }
}

class HermesCommandHelpSheet extends StatefulWidget {
  const HermesCommandHelpSheet({super.key, required this.onInsert});

  final HermesCommandInsertionResult Function(HermesCommandSpec command)
  onInsert;

  @override
  State<HermesCommandHelpSheet> createState() => _HermesCommandHelpSheetState();
}

class _HermesCommandHelpSheetState extends State<HermesCommandHelpSheet> {
  bool _draftMustBeEmpty = false;

  void _insert(HermesCommandSpec command) {
    if (ModalRoute.of(context)?.isCurrent != true) return;
    switch (widget.onInsert(command)) {
      case HermesCommandInsertionResult.inserted:
        Navigator.maybePop(context);
      case HermesCommandInsertionResult.draftMustBeEmpty:
        setState(() => _draftMustBeEmpty = true);
      // A stale composer inserted nothing, so popping would claim it did.
      case HermesCommandInsertionResult.stale:
        break;
    }
  }

  Widget _controlHelp(String text) {
    final menu = text.indexOf('⋯');
    if (menu < 0) return Text(text);
    // Render the real menu mark instead of depending on a text font's glyph.
    return Semantics(
      container: true,
      label: text,
      child: ExcludeSemantics(
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(text: text.substring(0, menu)),
              const WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: RotatedBox(
                  quarterTurns: 1,
                  child: Icon(AppIcons.moreVert, size: AppSpacing.l),
                ),
              ),
              TextSpan(text: text.substring(menu + 1)),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsetsDirectional.fromSTEB(
          AppSpacing.xl,
          PlatformUI.isDesktop ? AppSpacing.xl : 0,
          AppSpacing.xl,
          MediaQuery.viewInsetsOf(context).bottom + AppSpacing.xl,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l10n.hermesCommands,
              style: AppTypography.sheetTitle.copyWith(
                color: context.chroma.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.m),
            _controlHelp(l10n.hermesControlHelp),
            const SizedBox(height: AppSpacing.m),
            for (var index = 0; index < hermesCommandCatalog.length; index++)
              _HermesCommandRow(
                command: hermesCommandCatalog[index],
                index: index,
                description: hermesCommandCatalog[index].descriptionOf(l10n),
                onInsert: () => _insert(hermesCommandCatalog[index]),
              ),
            if (_draftMustBeEmpty)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.s),
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    l10n.hermesCommandDraftMustBeEmpty,
                    key: const ValueKey('hermes-command-draft-blocked'),
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              ),
            const SizedBox(height: AppSpacing.l),
            Text(l10n.hermesSchedulingHelp),
            const SizedBox(height: AppSpacing.s),
            Text(l10n.hermesLinkedCompatibilityHelp),
          ],
        ),
      ),
    );
  }
}

class _HermesCommandRow extends StatefulWidget {
  const _HermesCommandRow({
    required this.command,
    required this.index,
    required this.description,
    required this.onInsert,
  });

  final HermesCommandSpec command;
  final int index;
  final String description;
  final VoidCallback onInsert;

  @override
  State<_HermesCommandRow> createState() => _HermesCommandRowState();
}

class _HermesCommandRowState extends State<_HermesCommandRow> {
  static const _maxStaggeredRows = 24;
  Timer? _entrance;
  bool _shown = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.reduce(context)) {
      _entrance?.cancel();
      _shown = true;
    } else if (!_shown && _entrance == null) {
      _entrance = Timer(
        AppMotionFx.hermesCommandRowStagger *
            (widget.index.clamp(0, _maxStaggeredRows) + 1),
        () {
          _entrance = null;
          if (mounted) setState(() => _shown = true);
        },
      );
    }
  }

  @override
  void dispose() {
    _entrance?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shown = _shown || AppMotion.reduce(context);
    return AnimatedOpacity(
      opacity: shown ? 1 : 0,
      duration: AppMotion.accessible(context, AppMotion.slow),
      curve: AppMotion.easeOut,
      child: AnimatedSlide(
        offset: shown ? Offset.zero : const Offset(0, .1),
        duration: AppMotion.accessible(context, AppMotion.slow),
        curve: AppMotion.easeOut,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: context.chroma.borderSubtle),
            ),
          ),
          child: TextButton(
            key: ValueKey('hermes-insert-${widget.command.name}'),
            onPressed: widget.onInsert,
            style: TextButton.styleFrom(
              minimumSize: const Size(double.infinity, 56),
              padding: const EdgeInsetsDirectional.symmetric(vertical: 10),
              alignment: AlignmentDirectional.centerStart,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                SizedBox(
                  width: 104,
                  child: Text(
                    widget.command.literal,
                    textDirection: TextDirection.ltr,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.keyMono.copyWith(
                      color: context.chroma.accentInk,
                    ),
                  ),
                ),
                Expanded(
                  child: Text(
                    widget.description,
                    style: AppTypography.rowTitleDense.copyWith(
                      fontWeight: FontWeight.w400,
                      color: context.chroma.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

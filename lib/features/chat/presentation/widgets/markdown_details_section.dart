// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import 'lightweight_markdown.dart';

/// Shared, local-state Markdown disclosure for every conversation type.
class MarkdownDetailsSection extends StatefulWidget {
  const MarkdownDetailsSection({
    super.key,
    required this.summary,
    required this.bodyBuilder,
    this.initiallyOpen = false,
    this.isClosed = true,
    this.onLinkTap,
  });

  final String summary;
  final WidgetBuilder bodyBuilder;
  final bool initiallyOpen;
  final bool isClosed;
  final ValueChanged<String>? onLinkTap;

  @override
  State<MarkdownDetailsSection> createState() => _MarkdownDetailsSectionState();
}

class _MarkdownDetailsSectionState extends State<MarkdownDetailsSection>
    with SingleTickerProviderStateMixin {
  late bool _expanded = widget.initiallyOpen;
  late final _controller = AnimationController(
    vsync: this,
    duration: AppMotion.med,
    value: _expanded ? 1 : 0,
  );
  late final _animation = CurvedAnimation(
    parent: _controller,
    curve: AppMotion.easeOut,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncToggle(context, _controller, active: _expanded);
  }

  @override
  void didUpdateWidget(covariant MarkdownDetailsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A streaming disclosure becomes a normal closed disclosure on completion.
    if (!oldWidget.isClosed && widget.isClosed) {
      _expanded = widget.initiallyOpen;
      AppMotion.syncToggle(context, _controller, active: _expanded);
    }
  }

  void _toggle() {
    setState(() {
      _expanded = !_expanded;
      AppMotion.syncToggle(context, _controller, active: _expanded);
    });
  }

  @override
  void dispose() {
    _animation.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            button: true,
            expanded: _expanded,
            label: widget.summary,
            hint: _expanded
                ? l10n.agentRunPaneCollapse
                : l10n.agentRunPaneExpand,
            onTap: _toggle,
            child: Shortcuts(
              shortcuts: const {
                SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
              },
              child: Material(
                color: context.chroma.surface,
                borderRadius: AppRadius.rPill,
                child: InkWell(
                  onTap: _toggle,
                  borderRadius: AppRadius.rPill,
                  excludeFromSemantics: true,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 44),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.m,
                        vertical: AppSpacing.xs,
                      ),
                      child: Row(
                        children: [
                          ExcludeSemantics(
                            child: Icon(
                              _expanded
                                  ? AppIcons.chevronDown
                                  : AppIcons.chevronRight,
                              color: context.chroma.textSecondary,
                              size: 18,
                            ),
                          ),
                          const SizedBox(width: AppSpacing.s),
                          Expanded(
                            child: ExcludeSemantics(
                              child: LightweightMarkdown(
                                content: widget.summary,
                                selectionOwnedByAncestor: true,
                                linkInk: MarkdownLinkInk.inheritedForeground,
                                style: AppTypography.controlLabel.copyWith(
                                  fontWeight: FontWeight.w400,
                                  color: context.chroma.textSecondary,
                                ),
                                onLinkTap: (url, _) =>
                                    widget.onLinkTap?.call(url),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          AnimatedBuilder(
            animation: _controller,
            builder: (context, _) {
              // Unmount at rest: hidden text cannot join ancestor selection.
              if (_controller.isDismissed && !_expanded) {
                return const SizedBox.shrink();
              }
              return ExcludeSemantics(
                excluding: !_expanded,
                child: IgnorePointer(
                  ignoring: !_expanded,
                  child: SizeTransition(
                    sizeFactor: _animation,
                    alignment: Alignment.topCenter,
                    child: Container(
                      margin: const EdgeInsets.only(top: AppSpacing.s),
                      padding: const EdgeInsetsDirectional.only(
                        start: AppSpacing.m,
                      ),
                      decoration: BoxDecoration(
                        border: BorderDirectional(
                          start: BorderSide(
                            color: context.chroma.borderSubtle,
                            width: 2,
                          ),
                        ),
                      ),
                      child: widget.bodyBuilder(context),
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

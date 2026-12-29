// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../agent/domain/runtime/runtime_route.dart';
import 'chat_input/runtime_composer_intent.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Plain-model web toggle shown above the composer in the empty chat state.
///
/// Attachments use the composer's add-to-chat menu.
class EmptyStatePillRow extends ConsumerWidget {
  const EmptyStatePillRow({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    return _buildRuntime(context, ref, l10n);
  }

  /// Runtime v2: no Research pill (Deep research lives in the composer's "+"
  /// menu), and Web only for models without tool calling, where it is the
  /// same plain-path toggle the composer shows.
  Widget _buildRuntime(
    BuildContext context,
    WidgetRef ref,
    AppLocalizations l10n,
  ) {
    final plain =
        ref.watch(runtimeComposerRouteProvider) == RuntimeRoute.v2Plain;
    if (!plain) return const SizedBox.shrink();
    final webActive = ref.watch(runtimePlainWebSearchProvider);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
      child: Row(
        children: [
          _Pill(
            icon: AppIcons.travelExplore,
            label: l10n.web,
            active: webActive,
            onTap: () =>
                ref.read(runtimePlainWebSearchProvider.notifier).state =
                    !webActive,
          ),
        ],
      ),
    );
  }
}

class _Pill extends StatefulWidget {
  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  const _Pill({
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  @override
  State<_Pill> createState() => _PillState();
}

class _PillState extends State<_Pill> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final fg = widget.active || _hovered
        ? context.chroma.accent
        : context.chroma.textSecondary;
    final bg = widget.active
        ? context.chroma.accentContainer
        : (_hovered ? context.chroma.surfaceRaised : context.chroma.surface);
    final border = widget.active || _hovered
        ? context.chroma.accentBorder
        : context.chroma.borderSubtle;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: widget.onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: AppRadius.rPill,
            border: Border.all(color: border, width: 1),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(widget.icon, size: 16, color: fg),
              const SizedBox(width: 6),
              Text(
                widget.label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// How long catch-up has to last before it is worth telling the user about.
const Duration hermesCatchUpShowDelay = Duration(milliseconds: 400);

/// How long the indicator stays once shown, so a pass that ends immediately
/// after it appears does not read as a flash.
const Duration hermesCatchUpMinimumVisible = Duration(milliseconds: 600);

/// Reserved height of the progress line. Always occupied, shown or not, so
/// the transcript never moves when catch-up starts or ends.
const double hermesCatchUpIndicatorHeight = 2;

/// Debounce shared by the two catch-up affordances.
///
/// They are separate widgets because they live in different places — the line
/// sits under the app bar and the subtitle inside it — but they are driven by
/// the same `catchingUp` value from the same build, so running the identical
/// timer policy in each keeps them in step without threading a controller
/// through the chat screen.
mixin _HermesCatchUpDebounce<T extends StatefulWidget> on State<T> {
  /// The raw, undebounced truth from the delivery projection.
  bool get catchingUp;

  void onVisibilityChanged(bool visible) {}

  bool get isShowing => _visible;

  bool _visible = false;
  bool _holdingMinimum = false;
  bool _hideWhenHoldEnds = false;
  Timer? _showTimer;
  Timer? _holdTimer;

  @override
  void initState() {
    super.initState();
    _syncCatchUp();
  }

  @override
  void didUpdateWidget(covariant T oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncCatchUp();
  }

  @override
  void dispose() {
    _showTimer?.cancel();
    _holdTimer?.cancel();
    super.dispose();
  }

  void _syncCatchUp() {
    if (catchingUp) {
      _hideWhenHoldEnds = false;
      if (_visible || _showTimer != null) return;
      _showTimer = Timer(hermesCatchUpShowDelay, _show);
      return;
    }
    _showTimer?.cancel();
    _showTimer = null;
    if (!_visible) return;
    if (_holdingMinimum) {
      _hideWhenHoldEnds = true;
      return;
    }
    setState(() => _visible = false);
    onVisibilityChanged(false);
  }

  void _show() {
    _showTimer = null;
    if (!mounted) return;
    setState(() => _visible = true);
    onVisibilityChanged(true);
    _holdingMinimum = true;
    _holdTimer = Timer(hermesCatchUpMinimumVisible, () {
      _holdTimer = null;
      _holdingMinimum = false;
      if (!_hideWhenHoldEnds || !mounted) return;
      _hideWhenHoldEnds = false;
      setState(() => _visible = false);
      onVisibilityChanged(false);
    });
  }
}

/// A calm 2 px line under the Hermes app bar while the relay backlog is
/// being fetched and applied.
///
/// Carries no semantics: [HermesCatchUpSubtitle] is the announced affordance,
/// and two live regions for one state would double-announce it.
class HermesCatchUpIndicator extends StatefulWidget {
  const HermesCatchUpIndicator({required this.catchingUp, super.key});

  final bool catchingUp;

  @override
  State<HermesCatchUpIndicator> createState() => _HermesCatchUpIndicatorState();
}

class _HermesCatchUpIndicatorState extends State<HermesCatchUpIndicator>
    with _HermesCatchUpDebounce<HermesCatchUpIndicator> {
  @override
  bool get catchingUp => widget.catchingUp;

  @override
  Widget build(BuildContext context) {
    // Reduced motion keeps the same meaning — "this chat is busy" — as a
    // static accent rule instead of a travelling one.
    final reduced = AppMotion.reduce(context);
    return ExcludeSemantics(
      child: SizedBox(
        height: hermesCatchUpIndicatorHeight,
        // The indeterminate indicator is mounted only while it is shown: a
        // repeating ticker parked at opacity zero would animate forever in
        // every Hermes chat.
        child: AnimatedSwitcher(
          duration: AppMotion.accessible(context, AppMotion.fast),
          child: isShowing
              ? LinearProgressIndicator(
                  key: const ValueKey('hermes-catch-up-line'),
                  minHeight: hermesCatchUpIndicatorHeight,
                  value: reduced ? 1 : null,
                  color: context.chroma.accent,
                  backgroundColor: Colors.transparent,
                )
              : const SizedBox.shrink(),
        ),
      ),
    );
  }
}

/// The quiet "Syncing…" subtitle beside the Hermes chat title.
///
/// Absent rather than transparent while idle, so the title keeps exactly the
/// width and position it has today and the live region only speaks on a real
/// transition.
class HermesCatchUpSubtitle extends StatefulWidget {
  const HermesCatchUpSubtitle({
    required this.catchingUp,
    this.leadingSeparator = true,
    this.color,
    this.onVisibilityChanged,
    super.key,
  });

  final bool catchingUp;
  final bool leadingSeparator;
  final Color? color;
  final ValueChanged<bool>? onVisibilityChanged;

  @override
  State<HermesCatchUpSubtitle> createState() => _HermesCatchUpSubtitleState();
}

class _HermesCatchUpSubtitleState extends State<HermesCatchUpSubtitle>
    with _HermesCatchUpDebounce<HermesCatchUpSubtitle> {
  @override
  bool get catchingUp => widget.catchingUp;

  @override
  void onVisibilityChanged(bool visible) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onVisibilityChanged?.call(visible);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!isShowing) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    // Bounded rather than flexible: a `Flexible` returned from `build` is not
    // a direct child of the row that lays this out. The cap keeps a long
    // translation from squeezing the title instead of ellipsising itself.
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: AppSpacing.xxl * 4),
      child: Padding(
        padding: const EdgeInsetsDirectional.only(start: 2),
        child: Semantics(
          liveRegion: true,
          child: Text(
            '${widget.leadingSeparator ? ' · ' : ''}${l10n.syncing}',
            key: const ValueKey('hermes-catch-up-subtitle'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTypography.supporting.copyWith(
              fontSize: 11,
              color: widget.color ?? context.chroma.textTertiary,
            ),
          ),
        ),
      ),
    );
  }
}

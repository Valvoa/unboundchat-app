// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../core/config/app_chroma.dart';
import '../../core/config/app_icons.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import 'open_rail/kit/empty_state.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_event.dart';
import '../../services/logging/log_fields.dart';

/// The amount of visual space an [AsyncValueView] error state occupies.
///
/// Neither style fits a badge-sized surface — a status chip, a count pill, an
/// icon adornment. [inline] is a bordered row with a text label and an optional
/// 44-pixel retry target, so substituting it for a 12-pixel chip will overflow
/// whatever tight space the chip was sized for. Those surfaces should pass
/// `invisibleBecause` with a reason naming the visible error that covers the
/// same failure elsewhere; the structured log is emitted either way.
enum AsyncErrorStyle {
  /// A compact affordance embedded in a larger screen. Assumes at least a full
  /// row of width — not suitable for a chip or an icon-sized slot.
  inline,

  /// A centred affordance for a whole screen or section.
  panel,
}

/// Renders an [AsyncValue] with a visible, logged failure state by default.
///
/// This is the rendering counterpart to `runGuardedAction`: every error is
/// represented by exactly one structured log line and, normally, a visible
/// recovery affordance.
///
/// [invisibleBecause] is a deliberate escape hatch for decorative or duplicate
/// surfaces where another visible error would be misleading. It must contain a
/// specific written reason. [degradedInstead] is a separate escape hatch for a
/// surface that must remain present but cannot truthfully render its normal
/// state; [degradedBecause] must explain that substitution. Neither escape
/// hatch suppresses the structured log. Both reasons are logged as tokens, so
/// write them as lower snake case identifiers (`badge_reports_its_own_failure`).
///
/// [fields] adds privacy-safe structured context to that log. Primitive-owned
/// bookkeeping fields take precedence over caller-supplied keys.
final _reasonToken = RegExp(r'^[a-z][a-z0-9_]{0,63}$');

extension AsyncValueView<T> on AsyncValue<T> {
  Widget view({
    required Widget Function(T value) data,
    Widget Function()? loading,
    required LogEvent event,
    AsyncErrorStyle style = AsyncErrorStyle.inline,
    VoidCallback? onRetry,
    String? invisibleBecause,
    Map<String, LogValue>? fields,
    Widget Function()? degradedInstead,
    String? degradedBecause,
  }) {
    assert(
      degradedInstead == null ||
          (degradedBecause != null && degradedBecause.trim().isNotEmpty),
    );
    assert(degradedInstead == null || invisibleBecause == null);
    assert(
      invisibleBecause == null || _reasonToken.hasMatch(invisibleBecause),
      'invisibleBecause must be a lower snake case identifier',
    );
    assert(
      degradedBecause == null || _reasonToken.hasMatch(degradedBecause),
      'degradedBecause must be a lower snake case identifier',
    );

    final hiddenReason = invisibleBecause?.trim();
    final degradedReason = degradedBecause?.trim();

    return when(
      data: data,
      loading:
          loading ??
          () => const Center(
            child: SizedBox.square(
              dimension: AppSpacing.xl,
              child: CircularProgressIndicator(),
            ),
          ),
      error: (error, stackTrace) => _LoggedAsyncError(
        error: error,
        stackTrace: stackTrace,
        event: event,
        style: style,
        onRetry: onRetry,
        fields: fields == null ? null : Map.unmodifiable(fields),
        invisibleBecause: hiddenReason == null || hiddenReason.isEmpty
            ? null
            : hiddenReason,
        degradedInstead: degradedInstead,
        degradedBecause: degradedReason == null || degradedReason.isEmpty
            ? null
            : degradedReason,
      ),
    );
  }
}

class _LoggedAsyncError extends StatefulWidget {
  const _LoggedAsyncError({
    required this.error,
    required this.stackTrace,
    required this.event,
    required this.style,
    required this.onRetry,
    required this.fields,
    required this.invisibleBecause,
    required this.degradedInstead,
    required this.degradedBecause,
  });

  final Object error;
  final StackTrace stackTrace;
  final LogEvent event;
  final AsyncErrorStyle style;
  final VoidCallback? onRetry;
  final Map<String, LogValue>? fields;
  final String? invisibleBecause;
  final Widget Function()? degradedInstead;
  final String? degradedBecause;

  @override
  State<_LoggedAsyncError> createState() => _LoggedAsyncErrorState();
}

class _LoggedAsyncErrorState extends State<_LoggedAsyncError> {
  @override
  void initState() {
    super.initState();
    _logError();
  }

  @override
  void didUpdateWidget(_LoggedAsyncError oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.error, oldWidget.error) ||
        widget.event != oldWidget.event ||
        widget.invisibleBecause != oldWidget.invisibleBecause ||
        widget.degradedBecause != oldWidget.degradedBecause ||
        !mapEquals(widget.fields, oldWidget.fields)) {
      _logError();
    }
  }

  void _logError() {
    AppLogger.instance.event(
      widget.event,
      fields: <String, LogValue>{
        ...asyncReadFailureFields(widget.error),
        ...?widget.fields,
        if (widget.invisibleBecause case final reason?)
          'invisibleBecause': LogValue.token(reason),
        if (widget.degradedBecause case final reason?)
          'degradedBecause': LogValue.token(reason),
      },
      error: widget.error,
      stackTrace: widget.stackTrace,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.invisibleBecause != null) {
      return const SizedBox.shrink();
    }
    if (widget.degradedInstead case final substitute?) {
      return substitute();
    }

    final l10n = AppLocalizations.of(context)!;
    final message = l10n.couldNotLoadThisSection;
    final content = switch (widget.style) {
      AsyncErrorStyle.inline => _InlineAsyncError(
        message: message,
        retryLabel: l10n.retry,
        onRetry: widget.onRetry,
      ),
      AsyncErrorStyle.panel => _PanelAsyncError(
        message: message,
        retryLabel: l10n.retry,
        onRetry: widget.onRetry,
      ),
    };

    return Semantics(
      container: true,
      liveRegion: true,
      label: message,
      child: content,
    );
  }
}

class _InlineAsyncError extends StatelessWidget {
  const _InlineAsyncError({
    required this.message,
    required this.retryLabel,
    required this.onRetry,
  });

  final String message;
  final String retryLabel;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: context.chroma.warningContainer,
        borderRadius: AppRadius.rS,
        border: Border.all(color: context.chroma.warning),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: AppSpacing.s,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              AppIcons.warningAmberOutlined,
              size: AppSpacing.xl,
              color: context.chroma.warning,
            ),
            const SizedBox(width: AppSpacing.m),
            Flexible(
              child: Text(
                message,
                style: AppTypography.supporting.copyWith(
                  color: context.chroma.textPrimary,
                ),
              ),
            ),
            if (onRetry != null) ...[
              const SizedBox(width: AppSpacing.s),
              _AsyncRetryButton(label: retryLabel, onPressed: onRetry!),
            ],
          ],
        ),
      ),
    );
  }
}

class _PanelAsyncError extends StatelessWidget {
  const _PanelAsyncError({
    required this.message,
    required this.retryLabel,
    required this.onRetry,
  });

  final String message;
  final String retryLabel;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxHeight < 300;
        return Center(
          child: SingleChildScrollView(
            child: OpenRailEmptyState(
              title: message,
              logo: compact ? 40 : 64,
              action: onRetry == null
                  ? null
                  : _AsyncRetryButton(label: retryLabel, onPressed: onRetry!),
            ),
          ),
        );
      },
    );
  }
}

class _AsyncRetryButton extends StatelessWidget {
  const _AsyncRetryButton({required this.label, required this.onPressed});

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: kMinInteractiveDimension),
      child: TextButton(
        onPressed: onPressed,
        style: ButtonStyle(
          foregroundColor: WidgetStatePropertyAll(context.chroma.warning),
          textStyle: const WidgetStatePropertyAll(AppTypography.compactLabel),
        ),
        child: Text(label),
      ),
    );
  }
}

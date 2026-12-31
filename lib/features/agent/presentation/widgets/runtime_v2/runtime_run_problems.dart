// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/utils/utf16_sanitizer.dart';
import '../../../../../services/agent/trace/agent_trace.dart';
import '../../../../../services/agent/trace/agent_tool_fault.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../shared/widgets/async_value_view.dart';
import 'runtime_activity_labels.dart';

final _runProblemsProvider = FutureProvider.autoDispose
    .family<List<AgentTraceRecord>, (String, int, bool)>((ref, key) async {
      var disposed = false;
      Timer? refresh;
      ref.onDispose(() {
        disposed = true;
        refresh?.cancel();
      });
      final records = await ref.watch(agentTraceReaderProvider).forRun(key.$1);
      final age = DateTime.now().difference(
        DateTime.fromMicrosecondsSinceEpoch(key.$2),
      );
      // Trace batches can flush just after the run snapshot. Keep an open
      // detail sheet current, then stop polling once the terminal trace lands.
      if (!disposed &&
          (key.$3 ||
              (!age.isNegative &&
                  age < const Duration(seconds: 15) &&
                  !records.any(
                    (record) => record.kind == AgentTraceKind.runEnded,
                  )))) {
        refresh = Timer(const Duration(seconds: 2), ref.invalidateSelf);
      }
      return [
        for (final record in records)
          if ((record.kind == AgentTraceKind.toolResult ||
                  record.kind == AgentTraceKind.modelResult) &&
              record.status != null &&
              record.status != AgentTraceStatus.ok)
            record,
      ];
    });

/// Compact failures from the private trace; successful calls stay in activity.
class RuntimeRunProblems extends ConsumerWidget {
  /// Reads the trace identified by its portable run id.
  const RuntimeRunProblems({
    super.key,
    required this.runId,
    this.revision = 0,
    this.active = false,
  });

  /// The same id the runtime used to open its trace.
  final String runId;

  /// Changing the run snapshot reloads newly flushed trace records.
  final int revision;

  /// Whether a live trace may still receive tool or model results.
  final bool active;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    return ref
        .watch(_runProblemsProvider((runId, revision, active)))
        .view(
          event: LogEvents.uiSectionUnavailable,
          style: AsyncErrorStyle.inline,
          onRetry: () =>
              ref.invalidate(_runProblemsProvider((runId, revision, active))),
          loading: () => const SizedBox.shrink(),
          data: (records) => records.isEmpty
              ? const SizedBox.shrink()
              : Padding(
                  padding: const EdgeInsets.symmetric(vertical: AppSpacing.s),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Semantics(
                        header: true,
                        child: Text(
                          l10n.runtimeProblems,
                          style: AppTypography.sectionTitle,
                        ),
                      ),
                      for (final record in records)
                        _ProblemRow(key: ValueKey(record.seq), record: record),
                    ],
                  ),
                ),
        );
  }
}

class _ProblemRow extends StatefulWidget {
  const _ProblemRow({super.key, required this.record});
  final AgentTraceRecord record;

  @override
  State<_ProblemRow> createState() => _ProblemRowState();
}

class _ProblemRowState extends State<_ProblemRow> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final record = widget.record;
    final code = record.faultCode;
    final label = code != null
        ? runtimeFaultLabel(l10n, code)
        : switch (record.status) {
            AgentTraceStatus.timeout => l10n.runtimeFaultTimeout,
            AgentTraceStatus.denied => l10n.agentPermissionDeniedStatus,
            AgentTraceStatus.cancelled => l10n.agentProgressCancelled,
            AgentTraceStatus.unknown => l10n.runtimeActivityStatusUnknown,
            _ => l10n.unknownError,
          };
    // Trace storage already redacts credentials. Bound display too, including
    // injected readers, so a corrupt record cannot build an unbounded layout.
    // The call cut at the work time limit stores a developer line with the raw
    // code; its title already says why, so the row shows no cause line.
    final cause = code == AgentFaultCode.budgetExhausted
        ? null
        : record.errorMessage;
    final boundedCause = cause == null
        ? null
        : cause.length <= 2000
        ? cause
        : '${cause.substring(0, 2000)}…';
    final elapsed = Duration(milliseconds: record.elapsedMs.clamp(0, 1 << 53));
    final offset =
        '${elapsed.inMinutes}:'
        '${elapsed.inSeconds.remainder(60).toString().padLeft(2, '0')}';
    final duration = record.durationMs;
    final time =
        '+$offset${duration == null ? '' : ' · ${runtimeActivityDuration(l10n, Duration(milliseconds: duration))}'}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${record.name ?? l10n.unknownError} · $label',
            style: AppTypography.controlValue.copyWith(
              color: context.chroma.textPrimary,
            ),
          ),
          Text(
            time,
            style: AppTypography.supporting.copyWith(
              color: context.chroma.textSecondary,
            ),
          ),
          if (boundedCause != null && boundedCause.isNotEmpty)
            Semantics(
              button: true,
              expanded: _expanded,
              child: InkWell(
                onTap: () => setState(() => _expanded = !_expanded),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 44),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          Utf16Sanitizer.prepareForTextLayout(boundedCause),
                          maxLines: _expanded ? null : 1,
                          overflow: _expanded ? null : TextOverflow.ellipsis,
                          style: AppTypography.supporting.copyWith(
                            color: context.chroma.textSecondary,
                          ),
                        ),
                      ),
                      Icon(
                        _expanded ? AppIcons.expandLess : AppIcons.expandMore,
                        size: 16,
                        color: context.chroma.textSecondary,
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Short cause labels; unknown extension codes stay visible verbatim.
String runtimeFaultLabel(AppLocalizations l10n, String code) => switch (code) {
  AgentFaultCode.argumentsInvalid ||
  AgentFaultCode.argumentsMissing ||
  AgentFaultCode.http400 => l10n.runtimeFaultArguments,
  AgentFaultCode.permissionDenied ||
  'denied' => l10n.agentPermissionDeniedStatus,
  AgentFaultCode.cancelled => l10n.agentProgressCancelled,
  AgentFaultCode.timeout ||
  AgentFaultCode.codeTimeout ||
  AgentFaultCode.browserActionTimeout => l10n.runtimeFaultTimeout,
  AgentFaultCode.networkUnreachable ||
  AgentFaultCode.dnsFailed ||
  AgentFaultCode.tlsFailed => l10n.agentFailureCategoryNetwork,
  AgentFaultCode.browserNavigationFailed => l10n.runtimeFaultPage,
  AgentFaultCode.http401 => l10n.agentFailureCategoryBlockedLogin,
  AgentFaultCode.http403 => l10n.runtimeFault403,
  AgentFaultCode.http404 ||
  AgentFaultCode.notFound ||
  AgentFaultCode.skillCatalogMismatch ||
  AgentFaultCode.browserTargetMissing => l10n.runtimeFaultNotFound,
  AgentFaultCode.http429 ||
  AgentFaultCode.rateLimited => l10n.agentFailureCategoryRateLimited,
  AgentFaultCode.http4xx ||
  AgentFaultCode.http5xx ||
  AgentFaultCode.modelProviderError => l10n.agentFailureCategoryNetwork,
  AgentFaultCode.tooLarge => l10n.runtimeFaultSize,
  AgentFaultCode.unsupportedFormat =>
    l10n.agentFailureCategoryUnsupportedOperation,
  AgentFaultCode.parseFailed => l10n.runtimeFaultResponse,
  AgentFaultCode.sandboxFailed ||
  AgentFaultCode.codeSyntaxError ||
  AgentFaultCode.codeRuntimeError => l10n.runtimeFaultCode,
  AgentFaultCode.modelContextOverflow => l10n.runtimeFaultContext,
  AgentFaultCode.modelEmptyResponse => l10n.runtimeFaultEmpty,
  AgentFaultCode.modelStalled => l10n.runtimeFaultStalled,
  AgentFaultCode.quotaExhausted => l10n.runtimeFaultQuota,
  AgentFaultCode.storageFailed => l10n.runtimeFaultStorage,
  AgentFaultCode.budgetExhausted => l10n.runtimeFaultBudget,
  AgentFaultCode.causeMissing ||
  AgentFaultCode.causeUnmapped ||
  AgentFaultCode.transportCauseMissing ||
  AgentFaultCode.stateInvalid ||
  AgentFaultCode.operationUnsupported ||
  AgentFaultCode.exceptionUntyped ||
  AgentFaultCode.runtimeError ||
  AgentFaultCode.thrownValue ||
  AgentFaultCode.traceCauseMissing ||
  AgentFaultCode.unknown => l10n.unknownError,
  _ => code,
};

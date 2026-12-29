// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/spacing.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../services/export/agent_log_export_providers.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';

// This owner outlives a dismissed dialog and account-bound callback rebuilds.
// The production callbacks retain their export/cleanup lease until settlement;
// a presentation deadline must never release it or admit a second export.
final _exportOwnerProvider = Provider((ref) => _ExportOwner());

class _ExportOwner {
  Future<void>? pending;
  int nextOperation = 0;

  Future<T> run<T>(Future<T> Function() action) async {
    assert(pending == null);
    final done = Completer<void>();
    pending = done.future;
    try {
      return await action();
    } finally {
      pending = null;
      done.complete();
    }
  }
}

/// Opens the private export options for a chat or one run and its children.
Future<void> showAgentLogExportDialog(
  BuildContext context, {
  int? conversationId,
  int? runId,
}) => showAppDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (_) =>
      AgentLogExportDialog(conversationId: conversationId, runId: runId),
);

/// Small, scrollable options dialog using the app's standard dialog surface.
class AgentLogExportDialog extends ConsumerStatefulWidget {
  /// Selects one chat or one run.
  const AgentLogExportDialog({super.key, this.conversationId, this.runId});

  /// Chat whose scheduled and child runs are included.
  final int? conversationId;

  /// Optional single run, including its child runs.
  final int? runId;

  @override
  ConsumerState<AgentLogExportDialog> createState() =>
      _AgentLogExportDialogState();
}

class _AgentLogExportDialogState extends ConsumerState<AgentLogExportDialog> {
  late final AgentLogExportActions _actions;
  bool _full = false;
  bool _busy = true;
  bool _error = false;
  bool _canLeave = false;
  late final _ExportOwner _owner;
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _actions = ref.read(agentLogExportActionsProvider);
    _owner = ref.read(_exportOwnerProvider);
    _prepare();
  }

  Future<void> _prepare() async {
    while (_owner.pending != null) {
      final pending = _owner.pending!;
      // A reopened dialog can leave immediately. It starts no work until the
      // original owner settles, and disposal retires this waiting request.
      setState(() => _canLeave = true);
      await pending;
      if (!mounted) return;
    }
    final bytes = await _perform(
      'prepare',
      () => _actions.prepare(
        conversationId: widget.conversationId,
        runId: widget.runId,
        full: _full,
      ),
    );
    if (mounted && bytes != null) setState(() => _bytes = bytes);
  }

  Future<void> _publish() async {
    final bytes = _bytes;
    if (_busy || bytes == null) return;
    final subject = AppLocalizations.of(context)!.agentLogExport;
    final published = await _perform('publish', () async {
      await _actions.publish(bytes, subject);
      return true;
    });
    if (mounted && published == true) Navigator.of(context).pop();
  }

  Future<T?> _perform<T>(String phase, Future<T> Function() action) async {
    final timer = Stopwatch()..start();
    final full = _full;
    final operationId = ++_owner.nextOperation;
    var settled = false;
    setState(() {
      _busy = true;
      _canLeave = false;
      _error = false;
      if (phase == 'prepare') _bytes = null;
    });
    void outcome(Object error, Duration elapsed) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.agentLogExportTimedOut
            : LogEvents.agentLogExportFailed,
        fields: {
          'operationId': LogValue.count(operationId),
          'phase': LogValue.token(phase),
          'fullContent': LogValue.flag(full),
          'elapsedMs': LogValue.elapsed(elapsed),
          'errorCode': LogValue.errorCode(
            stableDiagnosticErrorCode(error, 'storage'),
          ),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
    }

    final work = _owner.run(() async {
      AppLogger.instance.event(
        LogEvents.agentLogExportStarted,
        fields: {
          'operationId': LogValue.count(operationId),
          'phase': LogValue.token(phase),
          'fullContent': LogValue.flag(full),
        },
      );
      try {
        final value = await action();
        AppLogger.instance.event(
          LogEvents.agentLogExportOk,
          fields: {
            'operationId': LogValue.count(operationId),
            'phase': LogValue.token(phase),
            'fullContent': LogValue.flag(full),
            if (value is Uint8List) 'byteCount': LogValue.count(value.length),
            'elapsedMs': LogValue.elapsed(timer.elapsed),
          },
        );
        return value;
      } catch (error) {
        // Observe actual settlement even after the dialog's deadline/disposal.
        outcome(error, timer.elapsed);
        rethrow;
      } finally {
        settled = true;
      }
    });
    try {
      return await bounded(
        work,
        within: InteractionBudgets.longOperation,
        onTimeout: LogEvents.agentLogExportTimedOut,
        reportError: (error, elapsed) {
          // The work owner reports actual errors, including late failures.
          // Only a presentation deadline still needs its own unknown outcome.
          if (!settled) outcome(error, elapsed);
        },
      );
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is! TimeoutException;
          // Expiry permits leaving, never replaying uncertain native work.
          _canLeave = true;
        });
      }
      return null;
    } finally {
      if (mounted) setState(() => _busy = !settled);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return PopScope(
      canPop: !_busy || _canLeave,
      child: AppDialog(
        title: widget.runId == null
            ? l10n.agentLogExport
            : l10n.agentLogExportRun,
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: Text(l10n.agentLogFullContent),
              subtitle: Text(l10n.agentLogFullContentHelp),
              value: _full,
              onChanged: _busy
                  ? null
                  : (value) {
                      _full = value;
                      _prepare();
                    },
            ),
            const SizedBox(height: AppSpacing.m),
            if (_busy) ...[
              const LinearProgressIndicator(),
              const SizedBox(height: AppSpacing.s),
              Semantics(liveRegion: true, child: Text(l10n.agentLogPreparing)),
            ] else if (_bytes != null)
              Text(
                l10n.estimatedSize(
                  '${(_bytes!.length / 1024).toStringAsFixed(1)} KiB',
                ),
              ),
            if (_error)
              Semantics(
                liveRegion: true,
                child: Text(l10n.agentLogExportFailed),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: _busy && !_canLeave
                ? null
                : () => Navigator.of(context).pop(),
            child: Text(l10n.cancel),
          ),
          if (_error && _bytes == null)
            TextButton(
              onPressed: _busy ? null : _prepare,
              child: Text(l10n.retry),
            ),
          FilledButton(
            onPressed: _busy || _bytes == null ? null : _publish,
            child: Text(l10n.export),
          ),
        ],
      ),
    );
  }
}

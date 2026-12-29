// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/theme.dart' show AppButtonStyles;
import '../../../../core/errors/exceptions.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../byoc/data/agent_setup_policy.dart';
import '../../../byoc/data/model_access_evidence_provider.dart';
import '../../../byoc/domain/model_access_choice.dart';
import '../../../byoc/presentation/byoc_setup_forms.dart';
import '../../../e2e/data/agent_credentials_provider.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../widgets/model_access_picker.dart';
import '../widgets/model_access_problem.dart';
import 'hermes_model_access_screen.dart';
import 'hermes_model_add_page.dart';

/// Binds the approved model list to its encrypted gateway.
class HermesModelAccessPage extends ConsumerStatefulWidget {
  const HermesModelAccessPage({required this.gatewayId, super.key});
  final String gatewayId;
  @override
  ConsumerState<HermesModelAccessPage> createState() => _ModelAccessPageState();
}

class _ModelAccessPageState extends ConsumerState<HermesModelAccessPage> {
  late final AgentCredentialsDiagnostic _diagnostics;

  @override
  void initState() {
    super.initState();
    _diagnostics = ref.read(agentCredentialsDiagnosticProvider);
  }

  bool _busy = false;
  AgentCredentialsFailure? _failure;
  DateTime? _failureAt;
  String _provider = '';
  final _requestIds = <String, String>{};

  Future<void> _command(ModelProvider provider, {required bool remove}) async {
    if (_busy || !ref.read(agentSetupOfferedProvider)) return;
    final l = AppLocalizations.of(context)!;
    if (remove) {
      final confirmed = await showAppDialog<bool>(
        context: context,
        builder: (context) => AppDialog(
          title: l.hermesModelRemoveTitle(provider.name),
          body: Text(l.hermesModelRemoveMessage),
          actions: [
            TextButton(
              style: byocTouchButtonStyle,
              onPressed: () => Navigator.pop(context, false),
              child: Text(l.cancel),
            ),
            FilledButton(
              style: AppButtonStyles.danger(context.chroma)
                  .copyWith(
                    textStyle: Theme.of(
                      context,
                    ).filledButtonTheme.style?.textStyle,
                  )
                  .merge(byocTouchButtonStyle),
              onPressed: () => Navigator.pop(context, true),
              child: Text(l.hermesModelRemove),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted || _busy) return;
    }
    final refresh = ref.read(
      agentCredentialsStatusRefresherProvider(widget.gatewayId),
    );
    final operation = remove ? 'model_access_remove' : 'model_access_default';
    final action = '$operation:${provider.id}';
    String? requestId;
    final watch = Stopwatch()..start();
    setState(() {
      _busy = true;
      _failure = null;
      _provider = provider.name;
    });
    _log(operation, 'started');
    try {
      final client = ref.read(agentCredentialsClientProvider(widget.gatewayId));
      await _reconcile(client, action);
      requestId = _requestIds.putIfAbsent(action, newAgentCredentialsRequestId);
      if (remove) {
        await client.remove(provider.id, requestId: requestId);
      } else {
        await client.setDefault(provider.id, requestId: requestId);
      }
      _requestIds.remove(action);
      _log(operation, 'ok', elapsed: watch.elapsed);
      refresh();
      if (!mounted) return;
      AppFeedback.success(context, l.modelAccessApplied);
    } on Object catch (error) {
      final failure = error is AgentCredentialsException
          ? error.failure
          : AgentCredentialsFailure.unreachable;
      _log(operation, 'failed', error: error, elapsed: watch.elapsed);
      if (failure == AgentCredentialsFailure.restartFailed) {
        if (requestId != null) _requestIds.remove(action);
        refresh();
      } else if (modelAccessRereadFailures.contains(failure)) {
        refresh();
      }
      if (mounted) {
        setState(() {
          _failure = failure;
          _failureAt = DateTime.now().toUtc();
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reconcile(
    HermesAgentCredentialsClient client,
    String action,
  ) async {
    for (final pending in _requestIds.entries.toList()) {
      final status = await client.status(actionId: pending.value);
      final receipt = status.action;
      if (receipt == null || receipt['state'] == 'unknown') {
        throw const AgentCredentialsException(
          AgentCredentialsFailure.outcomeUnknown,
        );
      }
      if (receipt['state'] == 'not_found') {
        // Only a proven absent action may be superseded. A retry of that same
        // intent retains its exact ID; a different intent can now proceed.
        if (pending.key != action) _requestIds.remove(pending.key);
        continue;
      }
      // A completed receipt settles the old intent. This click may follow a
      // later credential/default change, so it must receive a fresh action ID.
      _requestIds.remove(pending.key);
    }
  }

  Future<bool> _reconcileBeforeAdd() async {
    if (_busy || !ref.read(agentSetupOfferedProvider)) return false;
    if (_requestIds.isEmpty) return true;
    const operation = 'model_access_reconcile';
    final watch = Stopwatch()..start();
    setState(() => _busy = true);
    _log(operation, 'started');
    try {
      await _reconcile(
        ref.read(agentCredentialsClientProvider(widget.gatewayId)),
        operation,
      );
      _log(operation, 'ok', elapsed: watch.elapsed);
      return mounted;
    } on Object catch (error) {
      _log(operation, 'failed', error: error, elapsed: watch.elapsed);
      if (mounted) {
        setState(() {
          _failure = error is AgentCredentialsException
              ? error.failure
              : AgentCredentialsFailure.unreachable;
          _failureAt = DateTime.now().toUtc();
        });
      }
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _log(
    String operation,
    String outcome, {
    Object? error,
    Duration? elapsed,
  }) => _diagnostics(
    switch (outcome) {
      'started' => LogEvents.apiAgentCredentialsStarted,
      'ok' => LogEvents.apiAgentCredentialsOk,
      'timedOut' => LogEvents.apiAgentCredentialsTimedOut,
      _ => agentCredentialsFailureEvent(error),
    },
    fields: {
      'operation': LogValue.token(operation),
      if (elapsed != null) 'durationMs': LogValue.elapsed(elapsed),
      if (error != null)
        ...failureReasonFields(
          error,
          fallbackCode: AppErrorCode.agentCredentialsRemoteFailed,
        ),
    },
  );

  @override
  Widget build(BuildContext context) {
    if (!ref.watch(agentSetupOfferedProvider)) return const SizedBox.shrink();
    final status = ref.watch(agentCredentialsStatusProvider(widget.gatewayId));
    final l = AppLocalizations.of(context)!;
    // Retained data during refresh is not a fresh successful status read.
    final value = status.hasError || status.isLoading
        ? null
        : status.asData?.value;

    // The evidence provider owns read-failure diagnostics.
    final evidence = ref
        .watch(modelAccessEvidenceProvider(widget.gatewayId))
        .asData
        ?.value;
    final failure =
        evidence?.completedAt != null &&
            _failureAt != null &&
            !evidence!.completedAt!.isBefore(_failureAt!)
        ? null
        : _failure;
    final modelWarning =
        evidence != null && evidence.deliveryState != ModelAccessState.verified;

    return HermesModelAccessScreen(
      loaded: value != null,
      statusError: status.hasError
          ? status.view(
              event: agentCredentialsFailureEvent(status.error),
              fields: {
                'operation': LogValue.token('model_access_status'),
                ...failureReasonFields(
                  status.error!,
                  fallbackCode: AppErrorCode.agentCredentialsRemoteFailed,
                ),
              },
              onRetry: () => ref.invalidate(
                agentCredentialsStatusProvider(widget.gatewayId),
              ),
              data: (_) => const SizedBox.shrink(),
            )
          : null,
      connected: [
        for (final p in value?.providers ?? <AgentConfiguredProvider>[])
          ConnectedModelAccess(
            provider: modelProviderNamed(p.provider),
            subscription: p.auth == AgentCredentialAuth.oauth,
            model: p.provider == value?.defaultProvider
                ? value?.defaultModel
                : null,
            isDefault: p.provider == value?.defaultProvider,
          ),
      ],
      busy: _busy,
      problem: failure != null
          ? modelAccessProblemText(l, failure, _provider)
          : modelWarning
          ? modelVerificationWarningText(
              l,
              reason: evidence.verificationReason,
              provider: modelProviderNamed(evidence.provider).name,
              restartFailed:
                  evidence.deliveryState == ModelAccessState.savedRestartFailed,
            )
          : null,
      warning: modelWarning || failure == AgentCredentialsFailure.restartFailed,
      onAdd: () async {
        if (!await _reconcileBeforeAdd() || !context.mounted) return;
        final warning = await Navigator.of(context)
            .push<AgentCredentialsFailure>(
              MaterialPageRoute(
                builder: (_) => HermesModelAddPage(gatewayId: widget.gatewayId),
              ),
            );
        if (mounted && warning != null) {
          setState(() {
            _failure = warning;
            _failureAt = DateTime.now().toUtc();
          });
        }
      },
      onMakeDefault: (provider) => unawaited(_command(provider, remove: false)),
      onRemove: (provider) => unawaited(_command(provider, remove: true)),
    );
  }
}

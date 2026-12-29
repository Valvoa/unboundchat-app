// SPDX-License-Identifier: MIT
import '../../../e2e/presentation/widgets/agent_identity_scope.dart';
import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../hermes/hermes_native_control.dart';
import 'hermes_native_controls_controller.dart';
import 'hermes_native_control_labels.dart';

/// Opens one intent. Repeated taps cannot create another queued message.
Future<void> showHermesNativeControlDialog(
  BuildContext context, {
  required HermesNativeControlsController controller,
  required HermesNativeControl control,
  String initialName = '',
}) => showAppDialog<void>(
  context: context,
  builder: (_) => HermesNativeControlDialog(
    controller: controller,
    control: control,
    initialName: initialName,
  ),
);

/// Existing dialog/input surfaces for one guarded native-control intent.
class HermesNativeControlDialog extends StatefulWidget {
  const HermesNativeControlDialog({
    required this.controller,
    required this.control,
    this.initialName = '',
    super.key,
  });
  final HermesNativeControlsController controller;
  final HermesNativeControl control;
  final String initialName;

  @override
  State<HermesNativeControlDialog> createState() => _ControlDialogState();
}

class _ControlDialogState extends State<HermesNativeControlDialog> {
  late final _value = TextEditingController(
    text: widget.control == HermesNativeControl.rename
        ? widget.initialName
        : '',
  );
  final _provider = TextEditingController();
  HermesNativeControlRequest? _request;
  HermesNativeControlSubmissionState? _state;
  bool _busy = false;
  bool _inputError = false;
  bool _listed = false;

  @override
  void dispose() {
    _value.dispose();
    _provider.dispose();
    super.dispose();
  }

  Future<void> _submit({bool list = false}) async {
    if (_busy ||
        _request != null ||
        ModalRoute.of(context)?.isCurrent != true ||
        !widget.controller.isCurrent) {
      return;
    }
    final value = _value.text.trim();
    HermesNativeControlRequest request;
    try {
      // Validate before the confirmation so malformed input can never ask to run.
      if (widget.control == HermesNativeControl.rollbackList && !list) {
        HermesNativeCommandBuilder.rollbackTo(value);
        setState(() => _busy = true);
        final confirmed = await _confirmRollback(value);
        if (!mounted) return;
        setState(() => _busy = false);
        if (!confirmed || !widget.controller.isCurrent) return;
      }
      request = switch (widget.control) {
        HermesNativeControl.rename => widget.controller.rename(value),
        HermesNativeControl.branchHere => widget.controller.branchHere(value),
        HermesNativeControl.modelOverride => widget.controller.modelOverride(
          value,
          provider: _provider.text.trim().isEmpty
              ? null
              : _provider.text.trim(),
        ),
        HermesNativeControl.rollbackList =>
          list
              ? widget.controller.checkpoints()
              : widget.controller.rollbackTo(value, confirmed: true),
        _ => throw ArgumentError('unsupported_dialog'),
      };
    } on ArgumentError {
      setState(() => _inputError = true);
      return;
    }
    setState(() {
      _busy = true;
      _inputError = false;
      _request = request;
    });
    final state = await request.submit();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _state = widget.controller.isCurrent
          ? state
          : HermesNativeControlSubmissionState.unconfirmed;
      if (list && widget.controller.isCurrent) _listed = true;
    });
  }

  Future<bool> _confirmRollback(String checkpoint) async {
    final l10n = AppLocalizations.of(context)!;
    return await showAppDialog<bool>(
          context: context,
          builder: (context) => AppDialog(
            title: l10n.hermesControlRollback,
            body: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(l10n.hermesControlRollbackConfirm),
                const SizedBox(height: AppSpacing.m),
                Text(
                  checkpoint,
                  textDirection: TextDirection.ltr,
                  style: AppTypography.keyMono,
                ),
              ],
            ),
            actions: [
              AppDialogButton(
                label: l10n.cancel,
                variant: AppDialogButtonVariant.ghost,
                onPressed: () => Navigator.pop(context, false),
              ),
              AppDialogButton(
                key: const ValueKey('hermes-control-confirm-rollback'),
                label: l10n.hermesControlRollback,
                variant: AppDialogButtonVariant.destructive,
                onPressed: () => Navigator.pop(context, true),
              ),
            ],
          ),
        ) ??
        false;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final control = widget.control;
    final title = hermesNativeControlLabel(l10n, control);
    final finished = _request != null;
    final checkpointReady =
        control != HermesNativeControl.rollbackList ||
        widget.controller.hasSubmittedCheckpointList;
    return AppDialog(
      title: title,
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            HermesNativeCommandBuilder.commandSpec(control).descriptionOf(l10n),
          ),
          const SizedBox(height: AppSpacing.m),
          if (control == HermesNativeControl.branchHere) ...[
            Text(l10n.hermesControlBranchHint),
            const SizedBox(height: AppSpacing.m),
          ],
          if (control == HermesNativeControl.rollbackList) ...[
            AppDialogButton(
              key: const ValueKey('hermes-control-list-checkpoints'),
              label: l10n.hermesControlCheckpoints,
              variant: AppDialogButtonVariant.ghost,
              onPressed: _busy || finished ? null : () => _submit(list: true),
            ),
            const SizedBox(height: AppSpacing.m),
          ],
          TextField(
            key: const ValueKey('hermes-control-value'),
            controller: _value,
            autofocus: true,
            enabled: !_busy && !finished && checkpointReady,
            textInputAction: control == HermesNativeControl.modelOverride
                ? TextInputAction.next
                : TextInputAction.done,
            decoration:
                appDialogInputDecoration(
                  context,
                  hint: '',
                  label: switch (control) {
                    HermesNativeControl.modelOverride => l10n.model,
                    HermesNativeControl.rollbackList =>
                      l10n.hermesControlCheckpoint,
                    _ => l10n.name,
                  },
                ).copyWith(
                  errorText: _inputError
                      ? l10n.hermesControlInvalidInput
                      : null,
                  errorMaxLines: 3,
                ),
            onChanged: (_) => setState(() => _inputError = false),
            onSubmitted: (_) {
              if (!_busy && !finished && _value.text.trim().isNotEmpty) {
                unawaited(_submit());
              }
            },
          ),
          if (control == HermesNativeControl.modelOverride) ...[
            const SizedBox(height: AppSpacing.m),
            TextField(
              key: const ValueKey('hermes-control-provider'),
              controller: _provider,
              enabled: !_busy && !finished,
              onChanged: (_) => setState(() => _inputError = false),
              decoration: appDialogInputDecoration(
                context,
                hint: '',
                label: l10n.provider,
              ),
            ),
          ],
          if (_busy || _state != null) ...[
            const SizedBox(height: AppSpacing.m),
            Semantics(
              liveRegion: true,
              child: Text(
                _busy
                    ? l10n.loading
                    : hermesNativeControlStateLabel(
                        l10n,
                        _state!,
                        agentName: AgentIdentityScope.nameOf(context),
                      ),
                key: const ValueKey('hermes-control-state'),
              ),
            ),
          ],
        ],
      ),
      actions: [
        AppDialogButton(
          label: finished ? l10n.close : l10n.cancel,
          variant: AppDialogButtonVariant.ghost,
          onPressed: () => Navigator.pop(context),
        ),
        if (!finished)
          AppDialogButton(
            key: const ValueKey('hermes-control-submit'),
            label: control == HermesNativeControl.rollbackList
                ? l10n.hermesControlRollback
                : title,
            onPressed: _busy || !checkpointReady || _value.text.trim().isEmpty
                ? null
                : () => _submit(),
          ),
        if (_listed && widget.controller.hasSubmittedCheckpointList)
          AppDialogButton(
            key: const ValueKey('hermes-control-choose-checkpoint'),
            label: l10n.hermesControlRollback,
            onPressed: () => setState(() {
              _request = null;
              _state = null;
              _listed = false;
            }),
          ),
      ],
    );
  }
}

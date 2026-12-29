// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/app_icons.dart';
import '../../../core/config/platform_ui.dart';
import '../../chat/presentation/desktop/workspace_expand_strip.dart';
import '../application/add_code_input.dart';
import 'add_code_scanner.dart';
import '../../../core/config/page_transitions.dart';
import '../../../l10n/app_localizations.dart';
import '../../settings/presentation/widgets/settings_row.dart';
import '../application/add_code_controller.dart';
import '../data/add_code_availability_provider.dart';
import '../data/add_code_provider.dart';
import '../data/e2e_devices_provider.dart';
import 'add_code_screen.dart';
import 'devices_screen.dart';

/// Every B entry point opens the same partition-owned joining operation.
class AddCodeEntryRow extends ConsumerWidget {
  const AddCodeEntryRow({this.onPaired, super.key});
  final VoidCallback? onPaired;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(addCodeAvailabilityProvider(null)).asData?.value != true) {
      return const SizedBox.shrink();
    }
    final l = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.devices,
      title: l.addCodeOtherDevice,
      subtitle: PlatformUI.isMobile
          ? l.addCodeOtherDeviceMobileHelp
          : l.addCodeOtherDeviceHelp,
      onTap: () => Navigator.of(context).push<bool>(
        platformPageRoute(builder: (_) => AddCodePage(onPaired: onPaired)),
      ),
    );
  }
}

/// A's Close only releases this projection; its partition controller survives.
class AddCodePage extends ConsumerStatefulWidget {
  const AddCodePage({this.binding, this.onPaired, super.key});
  final String? binding;
  final VoidCallback? onPaired;
  @override
  ConsumerState<AddCodePage> createState() => _AddCodePageState();
}

class _AddCodePageState extends ConsumerState<AddCodePage> {
  final _input = TextEditingController();
  late AddCodeController _screenController;
  late Object _screenScope;
  ProviderSubscription<AddCodeState>? _screenSubscription;
  late void Function(bool enabled, String reason) _keepScreenAwake;
  bool _left = false, _opening = true, _manualEntry = false;
  bool _cancelHere = false;
  @override
  void initState() {
    super.initState();
    final controller = ref.read(
      addCodeControllerProvider(widget.binding).notifier,
    );
    final awake = ref.read(addCodeScreenAwakeProvider);
    final lease = Object();
    _keepScreenAwake = (enabled, reason) =>
        awake.setEnabled(lease, enabled: enabled, reason: reason);
    _screenController = controller..setForeground(true);
    _screenScope = controller.operationScope;
    _screenSubscription = ref.listenManual(
      addCodeControllerProvider(widget.binding),
      (_, _) => _controllerChanged(),
    );
    _syncScreenAwake();
    // Riverpod publishes after the route has finished mounting.
    scheduleMicrotask(() {
      if (mounted) unawaited(_open(controller));
    });
  }

  void _controllerChanged() {
    _syncScreenAwake();
    // ChangeNotifier listeners also rebuilt with animations disabled. Riverpod
    // pauses watch subscriptions under TickerMode, but this display stays live.
    if (mounted && !TickerMode.valuesOf(context).enabled) setState(() {});
  }

  void _syncScreenAwake() {
    final view = _screenController.view;
    _keepScreenAwake(
      !view.isTerminal &&
          !view.localRejectionDurable &&
          !{
            AddCodePhase.entering,
            AddCodePhase.invalidInput,
          }.contains(view.phase),
      view.isTerminal ? 'final_state' : 'active_screen',
    );
  }

  Future<void> _open(AddCodeController controller) async {
    await controller.resumeOrReplace();
    if (mounted) setState(() => _opening = false);
  }

  @override
  void dispose() {
    _screenController.setForeground(false);
    _screenSubscription?.close();
    _keepScreenAwake(false, 'page_closed');
    _input.dispose();
    super.dispose();
  }

  void _done() {
    if (_left || !mounted) return;
    if (_screenController.localCancelRequested &&
        !_screenController.view.localRejectionDurable &&
        !_screenController.view.isTerminal) {
      return;
    }
    _left = true;
    final paired =
        ref
            .read(addCodeControllerProvider(widget.binding).notifier)
            .view
            .phase ==
        AddCodePhase.added;
    Navigator.of(context).pop(paired);
    if (widget.binding == null && paired) widget.onPaired?.call();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(addCodeControllerProvider(widget.binding));
    final controller = ref.read(
      addCodeControllerProvider(widget.binding).notifier,
    );
    if (!identical(_screenScope, controller.operationScope)) {
      if (!identical(_screenController, controller)) {
        _screenController.setForeground(false);
      }
      _screenScope = controller.operationScope;
      _screenSubscription?.close();
      _screenController = controller..setForeground(true);
      _screenSubscription = ref.listenManual(
        addCodeControllerProvider(widget.binding),
        (_, _) => _controllerChanged(),
      );
      _syncScreenAwake();
    }
    return Builder(
      builder: (context) {
        final current = state.view;
        final view =
            _opening &&
                current.isTerminal &&
                current.phase != AddCodePhase.addedBeforeCancel
            ? const AddCodeView(AddCodePhase.creating)
            : current;
        final owner = widget.binding != null;
        if (!_opening &&
            ((!owner && view.phase == AddCodePhase.added) ||
                (_cancelHere &&
                    controller.localCancelRequested &&
                    (view.localRejectionDurable &&
                            view.phase != AddCodePhase.addedBeforeCancel ||
                        view.isTerminal &&
                            view.outcome == AddCodeOutcome.refused)))) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            // A queued callback cannot close a replacement operation.
            if (mounted && identical(controller.view, view)) _done();
          });
        }
        final frame = _frameForView(
          view,
          owner: owner,
          manualEntry: _manualEntry,
          inputIsEmpty: _input.text.isEmpty,
        );
        final canClose =
            view.isTerminal ||
            owner &&
                {
                  AddCodePhase.unknown,
                  AddCodePhase.unavailable,
                  AddCodePhase.waiting,
                  AddCodePhase.added,
                  AddCodePhase.addedBeforeCancel,
                }.contains(view.phase) ||
            !owner &&
                {
                  AddCodePhase.entering,
                  AddCodePhase.invalidInput,
                  AddCodePhase.unavailable,
                  AddCodePhase.rejected,
                  AddCodePhase.unconfirmed,
                  AddCodePhase.upgradeRequired,
                  AddCodePhase.added,
                }.contains(view.phase);
        return PopScope(
          canPop: state.localCancelRequested
              ? view.localRejectionDurable || view.isTerminal
              : canClose,
          onPopInvokedWithResult: (popped, _) {
            if (!popped) {
              _cancelHere = true;
              unawaited(controller.reject(mismatch: false));
            }
          },
          child: AddCodeScreen(
            screen: frame,
            automatic: view.automatic,
            codeAlreadyUsed:
                !owner && view.endReason == AddCodeEndReason.codeAlreadyUsed,
            historyTooLong:
                !owner && view.endReason == AddCodeEndReason.historyTooLong,
            verifiedDeviceName: view.verifiedDeviceName,
            onScan: () async {
              final result = await Navigator.of(context).push<String>(
                platformPageRoute(
                  builder: (_) => const AddCodeScanner(),
                  settings: const RouteSettings(
                    name: WorkspaceExpandStrip.optOutName,
                  ),
                ),
              );
              if (!mounted ||
                  result == null ||
                  !identical(controller.view, view)) {
                return;
              }
              setState(() => _manualEntry = true);
              if (result.isEmpty) return;
              _input.text = normalizeAddCodeInput(result);
              if (!controller.busy && isCompleteAddCode(_input.text)) {
                unawaited(controller.submit(_input.text));
              }
            },
            onEnterCode: () => setState(() => _manualEntry = true),
            offerUnavailable: owner && view.phase == AddCodePhase.unavailable,
            deviceCode: view.code,
            sas: view.sas,
            remaining: view.remaining,
            input: _input,
            onChanged: (_) => setState(() {}),
            onPrimary: state.busy
                ? null
                : () {
                    if ({
                      AddCodePhase.comparing,
                      AddCodePhase.comparingWaiting,
                    }.contains(view.phase)) {
                      unawaited(controller.match());
                    } else if ({
                      AddCodePhase.entering,
                      AddCodePhase.invalidInput,
                    }.contains(view.phase)) {
                      if (isCompleteAddCode(_input.text)) {
                        unawaited(controller.submit(_input.text));
                      }
                    } else {
                      unawaited(controller.check());
                    }
                  },
            onPresented: owner ? null : controller.presented,
            onMismatch: () => controller.reject(mismatch: true),
            onCancel: () {
              _cancelHere = true;
              unawaited(controller.reject(mismatch: false));
            },
            onCopy: view.phase == AddCodePhase.showingCode
                ? controller.copy
                : null,
            onPaste: () async {
              final text = await controller.paste();
              if (!mounted || text == null) return;
              setState(() => _input.text = normalizeAddCodeInput(text));
            },
            onNewCode: () async {
              await controller.newCode();
              if (mounted) setState(_input.clear);
            },
            // The existing refusal action returns B to entry on this page.
            onDone: !owner && view.phase == AddCodePhase.rejected
                ? () async {
                    await controller.newCode();
                    if (mounted) setState(_input.clear);
                  }
                : _done,
            onRemove: () async {
              final binding = widget.binding;
              final device = view.deviceId;
              if (binding == null || device == null) return;
              await ref
                  .read(e2eDevicesControllerProvider(binding).notifier)
                  .revoke(device);
              if (!context.mounted) return;
              await Navigator.of(context).push<void>(
                platformPageRoute(
                  builder: (_) => E2eDevicesPage(gatewayId: binding),
                ),
              );
            },
          ),
        );
      },
    );
  }
}

// Services distinguish a proven refusal from an unresolved read even when
// they share a phase. Only the latter may keep a pending frame.
AddCodeFrame _frameForView(
  AddCodeView view, {
  required bool owner,
  required bool manualEntry,
  required bool inputIsEmpty,
}) => switch (view.phase) {
  _
      when view.isTerminal &&
          (owner || view.automatic) &&
          view.outcome == AddCodeOutcome.refused &&
          view.endReason == AddCodeEndReason.ownerExpired =>
    AddCodeFrame.aExpired,
  AddCodePhase.cancelled
      when view.automatic && view.endReason == AddCodeEndReason.peerEnded =>
    AddCodeFrame.aPeerCancelled,
  AddCodePhase.rejected when owner => AddCodeFrame.aPeerCancelled,
  _
      when view.isTerminal &&
          view.outcome != AddCodeOutcome.confirmed &&
          view.phase != AddCodePhase.invalidInput &&
          view.phase != AddCodePhase.rejected &&
          view.phase != AddCodePhase.upgradeRequired =>
    owner ? AddCodeFrame.aPeerCancelled : AddCodeFrame.b4,
  AddCodePhase.creating || AddCodePhase.showingCode => AddCodeFrame.a1,
  AddCodePhase.comparingWaiting => AddCodeFrame.a2Waiting,
  AddCodePhase.comparing => owner ? AddCodeFrame.a2 : AddCodeFrame.b3,
  AddCodePhase.waiting || AddCodePhase.unknown =>
    owner
        ? AddCodeFrame.aUnknown
        : view.sas.isEmpty
        ? AddCodeFrame.bPending
        : AddCodeFrame.b3b,
  AddCodePhase.added => AddCodeFrame.a3,
  AddCodePhase.addedBeforeCancel => AddCodeFrame.a3Cancelled,
  AddCodePhase.entering =>
    PlatformUI.isMobile && !manualEntry
        ? AddCodeFrame.bScan
        : inputIsEmpty
        ? AddCodeFrame.b1Empty
        : AddCodeFrame.b1Filled,
  AddCodePhase.invalidInput => AddCodeFrame.b1Error,
  AddCodePhase.checking => AddCodeFrame.b2,
  AddCodePhase.unavailable =>
    owner ? AddCodeFrame.aUnknown : AddCodeFrame.bPending,
  AddCodePhase.cancelled =>
    owner ? AddCodeFrame.aPeerCancelled : AddCodeFrame.b4,
  AddCodePhase.upgradeRequired => AddCodeFrame.b4Upgrade,
  AddCodePhase.unconfirmed => AddCodeFrame.bPending,
  AddCodePhase.rejected => AddCodeFrame.bRejected,
};

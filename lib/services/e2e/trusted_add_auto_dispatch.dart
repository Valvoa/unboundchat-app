// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../features/e2e/application/add_code_controller.dart';
import 'protocol/protocol.dart';
import 'add_code_refresh.dart';
import 'protocol/trusted_add_auto_discovery.dart';
import 'trusted_add_auto_diagnostics.dart';

/// Selection precedes any submission. Saved r7 work always routes to its
/// retained decoder, even when creation is disabled or discovery disappears.
final class TrustedAddAutoDispatch
    implements AddCodeActions, AddCodeForegroundActions {
  TrustedAddAutoDispatch({
    required this.legacy,
    required this.makeAuto,
    required this.savedAuto,
    required this.savedLegacy,
    required this.available,
    required this.owner,
  });
  final AddCodeActions legacy;
  final AddCodeActions Function() makeAuto;
  final Future<bool> Function() savedAuto, savedLegacy, available;
  final bool owner;
  AddCodeActions? _selected;
  AddCodeView? _preselection;
  bool? _automatic;
  bool _submitting = false, _closed = false, _rejected = false;
  bool _foreground = false, _startPending = false;
  AddCodeRefresh? _preselectionRetry;
  Future<void>? _starting;
  int _preselectionAttempts = 0;
  void _visibility(AddCodeActions actions) {
    if (actions case final AddCodeForegroundActions foreground) {
      foreground.setForeground(_foreground);
    }
  }

  void Function() _onChanged = () {};
  @override
  set onChanged(void Function() callback) {
    _onChanged = callback;
    legacy.onChanged = callback;
    if (_selected != null) _selected!.onChanged = callback;
  }

  @override
  AddCodeView get view => _preselection ?? _selected?.view ?? legacy.view;
  Future<bool> _available() async {
    try {
      return await available();
    } on Object catch (error) {
      if (error is AddAutoDiscoveryFallback) rethrow;
      AddAutoTrace(
        AddAutoOperation.discover,
        owner ? AddAutoSide.owner : AddAutoSide.joiner,
        phase: AddAutoPhase.discovery,
      ).failed(error);
      if (!await savedAuto()) {
        _preselection = AddCodeView(
          AddCodePhase.unavailable,
          automatic: true,
          terminal: true,
          outcome:
              error is TimeoutException ||
                  error is FormatException &&
                      const {
                        'delivery_unknown',
                        'temporarily_unavailable',
                      }.contains(error.message) ||
                  owner
              ? AddCodeOutcome.timedOut
              : AddCodeOutcome.refused,
        );
        _onChanged();
        if (owner && !_closed) {
          if (++_preselectionAttempts >= 4) {
            _preselectionRetry?.close();
            _preselectionRetry = null;
          } else {
            _preselectionRetry ??=
                AddCodeRefresh(refresh: _retrySelection, side: 'owner')
                  ..setForeground(_foreground)
                  ..start();
            _preselectionRetry!.retryQueued();
          }
        }
      }
      rethrow;
    }
  }

  Future<void> _retrySelection() async {
    _preselection = null;
    try {
      await start();
      // log-hygiene: ignore _available reports known discovery errors; AddAutoTrace.failed below reports timer-owned protected-mode failures with typed error and stable code.
    } on Object catch (error) {
      // _available already reports and projects its own discovery failure.
      // A failed protected-mode read must also be reported by this timer owner.
      if (_preselection == null) {
        AddAutoTrace(
          AddAutoOperation.discover,
          AddAutoSide.owner,
          phase: AddAutoPhase.discovery,
        ).failed(error);
        _preselection = const AddCodeView(
          AddCodePhase.unavailable,
          automatic: true,
          terminal: true,
          outcome: AddCodeOutcome.timedOut,
        );
        _preselectionRetry?.close();
        _preselectionRetry = null;
        _onChanged();
      }
    }
  }

  Future<AddCodeActions> _choose({bool discover = false}) async {
    if (_selected != null) return _selected!;
    final saved = await savedAuto();
    final automatic =
        saved || discover && !await savedLegacy() && await _available();
    // Availability can race another retained r7 selection. Recheck after the
    // await rather than treating an old absence callback as mode authority.
    final selectedAuto = automatic || await savedAuto();
    final selected = selectedAuto ? makeAuto() : legacy;
    selected.onChanged = _onChanged;
    _visibility(selected);
    _preselectionRetry?.close();
    _preselectionRetry = null;
    _preselectionAttempts = 0;
    _selected = selected;
    _preselection = null;
    _automatic = selectedAuto;
    return selected;
  }

  @override
  Future<void> start() =>
      _starting ??= _start().whenComplete(() => _starting = null);

  Future<void> _start() async {
    // B does not pin absence of v7 merely by opening an empty entry page.
    if (!owner && !await savedAuto() && _selected == null) {
      await legacy.start();
      return;
    }
    if (owner) _startPending = true;
    await (await _choose(discover: owner)).start();
    _startPending = false;
  }

  @override
  Future<void> submit(String input) async {
    if (owner) protocolFail('forbidden');
    if (_submitting || _closed) return;
    _preselection = null;
    _submitting = true;
    try {
      try {
        await (await _choose(discover: true)).submit(input);
        // log-hygiene: ignore _fallback reports the fixed observation, suppression or protected-store failure; this signal contains no transport exception.
      } on AddAutoDiscoveryFallback catch (observation) {
        await _fallback(input, observation);
      }
    } finally {
      _submitting = false;
    }
  }

  Future<void> _fallback(
    String input,
    AddAutoDiscoveryFallback observation,
  ) async {
    final trace = AddAutoTrace(
      AddAutoOperation.discover,
      AddAutoSide.joiner,
      legacy: true,
    );
    try {
      // Saved context wins even over an exact empty response. Failure to read
      // protected mode propagates; it can never reset the choice to legacy.
      if (_closed || _rejected || await savedAuto()) {
        trace.discovery('selected', 'upgrade_required');
        if (!_closed && !_rejected) {
          _selected ??= makeAuto()..onChanged = _onChanged;
          _automatic = true;
          _visibility(_selected!);
          await _selected!.start();
        }
        return;
      }
      await _selected?.close();
      _selected = legacy;
      _automatic = false;
      legacy.onChanged = _onChanged;
      _visibility(legacy);
      trace.discovery('empty', observation.code);
      await legacy.submit(input);
    } on Object catch (error) {
      trace.failed(error);
      rethrow;
    }
  }

  @override
  Future<void> presented() async => _selected?.presented();
  @override
  Future<void> match() async => _selected?.match();
  @override
  Future<void> reject({required bool mismatch}) async {
    _rejected = true;
    await (_selected ?? legacy).reject(mismatch: mismatch);
  }

  @override
  Future<void> check() async {
    if (owner && _startPending && _selected == null) {
      await start();
      return;
    }
    // An idle refresh has no discovery observation and cannot choose r6 after
    // a failed availability request. Only saved work may pin a decoder here.
    if (!owner &&
        _selected == null &&
        !await savedAuto() &&
        !await savedLegacy()) {
      return;
    }
    await (await _choose(discover: owner)).check();
  }

  @override
  Future<void> newCode() async {
    if (owner && _selected == null) {
      _rejected = false;
      await start();
      return;
    }
    _preselection = null;
    final selected = _selected ?? legacy;
    await selected.newCode();
    _rejected = false;
    if (_automatic == true) {
      _selected = null;
      _automatic = null;
      // The old operation's durable fence is complete before a new Add/entry.
      await start();
    }
  }

  @override
  void setForeground(bool visible) {
    _foreground = visible;
    _preselectionRetry?.setForeground(visible);
    final selected = _selected ?? legacy;
    if (selected case final AddCodeForegroundActions foreground) {
      foreground.setForeground(visible);
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    _preselectionRetry?.close();
    await _selected?.close();
    if (!identical(_selected, legacy)) await legacy.close();
  }
}

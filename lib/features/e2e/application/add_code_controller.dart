// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import '../../../core/async/bounded.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';

import '../../../services/e2e/add_code_diagnostics.dart';

/// Presentation states never confer protocol consent or installation authority.
enum AddCodePhase {
  creating,
  showingCode,
  comparingWaiting,
  comparing,
  waiting,
  unknown,
  added,
  addedBeforeCancel,
  entering,
  invalidInput,
  checking,
  unavailable,
  upgradeRequired,
  unconfirmed,
  rejected,
  cancelled,
}

/// A transport timeout leaves membership unknown; it never proves refusal.
enum AddCodeOutcome { pending, confirmed, refused, timedOut }

/// Display reasons come from verified protocol results, never a UI countdown.
/// [historyTooLong] is B's count of authenticated chain pages.
enum AddCodeEndReason {
  peerEnded,
  ownerExpired,
  codeAlreadyUsed,
  historyTooLong,
}

/// Only locally derived display data crosses this projection boundary.
final class AddCodeView {
  const AddCodeView(
    this.phase, {
    this.code = '',
    this.sas = '',
    this.remaining = Duration.zero,
    this.deviceId,
    this.verifiedDeviceName,
    this.automatic = false,
    this.endReason,
    this.localRejectionDurable = false,
    AddCodeOutcome? outcome,
    bool? terminal,
  }) : _outcome = outcome,
       _terminal = terminal;
  final AddCodePhase phase;
  final String code, sas;
  final Duration remaining;
  final String? deviceId, verifiedDeviceName;
  final bool automatic;
  final AddCodeEndReason? endReason;
  final bool localRejectionDurable;

  final AddCodeOutcome? _outcome;
  final bool? _terminal;

  /// Error frames can represent either a finished refusal or recoverable work.
  /// Services mark a proven terminal refusal without treating timeouts as one.
  bool get isTerminal =>
      _terminal ??
      switch (phase) {
        AddCodePhase.added ||
        AddCodePhase.addedBeforeCancel ||
        AddCodePhase.cancelled ||
        AddCodePhase.rejected ||
        AddCodePhase.invalidInput => true,
        AddCodePhase.creating ||
        AddCodePhase.showingCode ||
        AddCodePhase.comparingWaiting ||
        AddCodePhase.comparing ||
        AddCodePhase.waiting ||
        AddCodePhase.unknown ||
        AddCodePhase.entering ||
        AddCodePhase.checking ||
        AddCodePhase.unavailable ||
        AddCodePhase.upgradeRequired ||
        AddCodePhase.unconfirmed => false,
      };

  AddCodeOutcome get outcome =>
      _outcome ??
      switch (phase) {
        AddCodePhase.added ||
        AddCodePhase.addedBeforeCancel => AddCodeOutcome.confirmed,
        AddCodePhase.unconfirmed => AddCodeOutcome.timedOut,
        AddCodePhase.invalidInput ||
        AddCodePhase.unavailable ||
        AddCodePhase.upgradeRequired ||
        AddCodePhase.rejected ||
        AddCodePhase.cancelled => AddCodeOutcome.refused,
        _ => AddCodeOutcome.pending,
      };
}

/// One partition-owned operation is shared by every entry point and navigation.
abstract interface class AddCodeActions {
  AddCodeView get view;
  set onChanged(void Function() callback);
  Future<void> start();
  Future<void> submit(String input);
  Future<void> presented();
  Future<void> match();
  Future<void> reject({required bool mismatch});
  Future<void> check();
  Future<void> newCode();
  Future<void> close();
}

/// Optional visibility signal; the operation itself outlives the route.
abstract interface class AddCodeForegroundActions {
  void setForeground(bool visible);
}

/// Published display data at one controller notification boundary.
final class AddCodeState {
  const AddCodeState({
    required this.view,
    required this.busy,
    required this.localCancelRequested,
  });
  final AddCodeView view;
  final bool busy;
  final bool localCancelRequested;
}

/// Owns foreground callbacks; services retain reconciliation after page Close.
final class AddCodeController extends Notifier<AddCodeState> {
  AddCodeController(this.createActions, {this.onChanged});
  final void Function(Ref ref, AddCodePhase? previousPhase, AddCodeState next)?
  onChanged;
  final AddCodeActions Function(Ref ref) createActions;
  AddCodeActions get actions => _operation.actions;
  late _AddCodeControllerOperation _operation;

  /// Identifies the operation when Riverpod rebuilds this notifier in place.
  Object get operationScope => _operation;
  @override
  AddCodeState build() {
    late final _AddCodeControllerOperation operation;
    operation = _AddCodeControllerOperation(
      createActions(ref),
      () => state = operation._snapshot(),
    );
    _operation = operation;
    ref.onDispose(operation._dispose);
    AddCodePhase? lastPhase;
    var initialProjection = true;
    listenSelf((_, next) {
      // Building the initial snapshot was never a controller notification.
      if (initialProjection) {
        initialProjection = false;
        return;
      }
      final previousPhase = lastPhase;
      lastPhase = next.view.phase;
      onChanged?.call(ref, previousPhase, next);
    });
    return operation._snapshot();
  }

  // Preserve every notification, even when display values repeat.
  @override
  bool updateShouldNotify(AddCodeState previous, AddCodeState next) => true;

  AddCodeView get view => _operation.view;
  bool get busy => _operation.busy;
  bool get localCancelRequested => _operation.localCancelRequested;
  Future<void> resumeOrReplace() => _operation.resumeOrReplace();
  void setForeground(bool visible) => _operation.setForeground(visible);
  Future<void> start() => _operation.start();
  Future<void> submit(String input) => _operation.submit(input);
  Future<void> presented() => _operation.presented();
  Future<void> match() => _operation.match();
  Future<void> reject({required bool mismatch}) =>
      _operation.reject(mismatch: mismatch);
  Future<void> check() => _operation.check();
  Future<void> newCode() => _operation.newCode();
  Future<void> copy() => _operation.copyCode();
  Future<String?> paste() => _operation.paste();
}

final class _AddCodeControllerOperation {
  _AddCodeControllerOperation(this.actions, this._publish) {
    _setLocalCancelRequested(false);
    actions.onChanged = () {
      if (!_disposed) _publish();
    };
  }
  final AddCodeActions actions;
  final void Function() _publish;
  bool _disposed = false, busy = false;
  bool _localCancelRequested = false;
  bool get localCancelRequested => _localCancelRequested;

  void _setLocalCancelRequested(bool requested) {
    _localCancelRequested = requested;
    addCodeEvent(
      AddCodeOperation.rejection,
      'local_cancel_state',
      enabled: requested,
    );
  }

  Completer<void>? _foregroundDone;
  Future<void>? _replacement;
  // Retirement may still publish the previous operation's result. All entry
  // points share this transition until that work and replacement have finished.
  AddCodeView get view => _replacement != null
      ? const AddCodeView(AddCodePhase.creating)
      : actions.view;

  Future<void> resumeOrReplace() {
    if (_replacement != null) return _replacement!;
    if (!view.isTerminal ||
        _disposed ||
        view.phase == AddCodePhase.addedBeforeCancel) {
      return start();
    }
    AppLogger.instance.event(
      LogEvents.apiAddCodeReopenObserved,
      fields: {'phase': LogValue.name(view.phase)},
    );
    return newCode();
  }

  Future<void> _run(Future<void> Function() work) async {
    if (busy || _disposed) return;
    busy = true;
    final done = _foregroundDone = Completer<void>();
    _publish();
    try {
      await work();
      // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
    } on Object catch (error) {
      // The service has already projected the exact safe outcome. This boundary
      // also owns failures before a service can publish its state (storage).
      addCodeEvent(AddCodeOperation.reconcile, 'blocked', error: error);
    } finally {
      busy = false;
      _foregroundDone = null;
      done.complete();
      if (!_disposed) _publish();
    }
  }

  void setForeground(bool visible) {
    if (actions case final AddCodeForegroundActions foreground) {
      foreground.setForeground(visible);
    }
  }

  Future<void> start() => _run(actions.start);
  Future<void> submit(String input) => _run(() => actions.submit(input));
  Future<void> presented() async {
    if (_disposed) return;
    // Painting can finish before submit/check releases its foreground lock.
    // The service serializes this exact display context with protocol work.
    try {
      await actions.presented();
      // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
    } on Object catch (error) {
      addCodeEvent(AddCodeOperation.ready, 'blocked', error: error);
    }
  }

  Future<void> match() => _run(actions.match);
  Future<void> reject({required bool mismatch}) async {
    if (_disposed) return;
    // Rejection must reach the synchronous fence while a positive callback is
    // awaiting transport or storage. The foreground busy flag is not a lock.
    try {
      final replacement = _replacement;
      if (replacement != null && actions.view.isTerminal) {
        // Creating belongs to the replacement. Cancelling a finished operation
        // here would consume the tap and leave the fresh offer active.
        await replacement;
        if (_disposed) return;
      }
      if (!mismatch) _setLocalCancelRequested(true);
      await actions.reject(mismatch: mismatch);
      // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
    } on Object catch (error) {
      addCodeEvent(AddCodeOperation.rejection, 'blocked', error: error);
    }
  }

  Future<void> check() => _run(actions.check);
  Future<void> newCode() {
    if (_disposed) return Future<void>.value();
    if (_replacement != null) return _replacement!;
    _setLocalCancelRequested(false);
    final done = Completer<void>();
    _replacement = done.future;
    _publish();
    unawaited(_replace(done));
    return done.future;
  }

  Future<void> _replace(Completer<void> done) async {
    try {
      // A terminal result can paint before its foreground cleanup releases the
      // lock. Join it rather than silently dropping the request to start fresh.
      while (busy) {
        await _foregroundDone!.future;
      }
      await _run(actions.newCode);
    } finally {
      _replacement = null;
      if (!_disposed) _publish();
      done.complete();
    }
  }

  Future<void> copyCode() => _run(() async {
    try {
      if (view.phase != AddCodePhase.showingCode || view.code.isEmpty) return;
      addCodeEvent(AddCodeOperation.clipboard, 'started');
      await Clipboard.setData(ClipboardData(text: view.code));
      addCodeEvent(AddCodeOperation.clipboard, 'ok');
      // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
    } on Object catch (error) {
      addCodeEvent(AddCodeOperation.clipboard, 'unavailable', error: error);
    }
  });
  Future<String?> paste() async {
    try {
      addCodeEvent(AddCodeOperation.clipboard, 'started');
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      addCodeEvent(AddCodeOperation.clipboard, 'ok');
      return data?.text;
      // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
    } on Object catch (error) {
      addCodeEvent(AddCodeOperation.clipboard, 'unavailable', error: error);
      return null;
    }
  }

  AddCodeState _snapshot() => AddCodeState(
    view: view,
    busy: busy,
    localCancelRequested: localCancelRequested,
  );

  void _dispose() {
    _disposed = true;
    runDetachedAction(
      event: LogEvents.apiAddCodeDegraded,
      action: actions.close,
    );
  }
}

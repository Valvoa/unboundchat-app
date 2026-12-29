// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/local_data/set_aside_file_io.dart';
import '../../core/utils/app_directories.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';

/// Maximum caller wait for a device-choice commit, including time queued.
const previewVetoCommitBudget = Duration(milliseconds: 250);

enum _Choice { off, enablePending, on }

typedef _Marker = ({_Choice choice, bool terminal});

const _name = 'hermes_preview_veto';

Future<_Marker?> _readMarker(String root) async {
  try {
    final value = await File('$root/$_name').readAsString();
    return switch (value) {
      'off\nnone\n' => (choice: _Choice.off, terminal: false),
      'off\nterminal\n' => (choice: _Choice.off, terminal: true),
      'enablePending\nnone\n' => (
        choice: _Choice.enablePending,
        terminal: false,
      ),
      'enablePending\nterminal\n' => (
        choice: _Choice.enablePending,
        terminal: true,
      ),
      'on\nnone\n' => (choice: _Choice.on, terminal: false),
      'on\nterminal\n' => (choice: _Choice.on, terminal: true),
      _ => null,
    };
    // log-hygiene: ignore an absent or unreadable marker is the generic path
  } on Object {
    return null;
  }
}

/// Resolves the already-warmed CE documents directory on Android.
Future<String> resolveHermesPreviewVetoRoot() =>
    AppDirectories.getAppDataPath();

/// Uses a fresh read; the headless engine only caches the directory.
Future<bool> hermesPreviewVetoAllows(String? root) async =>
    root != null &&
    await _readMarker(root) == (choice: _Choice.on, terminal: false);

Future<void> _replaceMarker(String root, String contents) =>
    Isolate.run(() async {
      final temporary = File('$root/$_name.tmp');
      await temporary.writeAsString(contents, flush: true);
      await temporary.rename('$root/$_name');
      syncSetAsideDirectory(Directory(root));
    });

/// The foreground process owns all writes, independent of account rebuilds.
final hermesPreviewVetoProvider = Provider<HermesPreviewVeto?>((ref) {
  if (kIsWeb || !Platform.isAndroid) return null;
  return HermesPreviewVeto();
});

/// Serializes updates and binds reopening to a still-current native receipt.
final class HermesPreviewVeto {
  HermesPreviewVeto({
    Future<String> Function()? resolveRoot,
    Future<void> Function(String, String)? replace,
  }) : _resolveRoot = resolveRoot ?? resolveHermesPreviewVetoRoot,
       _replace = replace ?? _replaceMarker;

  final Future<String> Function() _resolveRoot;
  final Future<void> Function(String, String) _replace;
  Future<void> _queue = Future<void>.value();
  int _revision = 0;
  int _cutover = 0;
  int _durableCutover = 0;
  int _settledCutover = 0;
  bool? _requestedOn;

  /// Changes even when the intermediate ready partition sends no admission.
  int get cutoverSequence => _cutover;

  /// Whether the ordered writer still accepts this admission's receipt.
  bool isCurrentRevision(int revision) => revision == _revision;

  /// A durable off decision can outlive an interrupted preference save.
  Future<bool> isCommittedOff() async {
    try {
      return (await _readMarker(await _resolveRoot()))?.choice == _Choice.off;
    } on Object {
      AppLogger.instance.event(LogEvents.apiHermesPreviewDegraded);
      return false;
    }
  }

  /// Records an explicit choice ahead of the preference write.
  Future<void> choose(bool enabled) async {
    _requestedOn = enabled;
    _revision++;
    await _enqueue((root, marker) async {
      await _commit(root, (
        choice: enabled ? _Choice.enablePending : _Choice.off,
        terminal: _cutover != _settledCutover || marker?.terminal == true,
      ), marker);
    }).timeout(
      previewVetoCommitBudget,
      onTimeout: () =>
          AppLogger.instance.event(LogEvents.apiHermesPreviewDegraded),
    );
  }

  /// A cutover observer enqueues this after durable partition readiness.
  void completedCutover() {
    final cutover = ++_cutover;
    _revision++;
    unawaited(
      _enqueue((root, marker) async {
        await _commit(
          root,
          (choice: marker?.choice ?? _Choice.enablePending, terminal: true),
          marker,
          force: true,
        );
        _durableCutover = cutover;
      }),
    );
  }

  /// Reconciles local choice and owner before any attempt to open the marker.
  Future<void> reconcile({
    required bool savedOn,
    required bool Function() isCurrent,
    required Future<bool> Function(bool, bool, int) admit,
  }) async {
    final revision = ++_revision;
    final cutover = _cutover;
    _Marker? pending;
    await _enqueue((root, marker) async {
      if (!isCurrent() || revision != _revision) return;
      final on =
          savedOn &&
          _requestedOn != false &&
          (marker?.choice != _Choice.off || _requestedOn == true);
      final choice = !on
          ? _Choice.off
          : marker?.choice == _Choice.on
          ? _Choice.on
          : _Choice.enablePending;
      final next = (
        choice: choice,
        terminal: cutover != _settledCutover || marker?.terminal == true,
      );
      // A replacement can fail after rename but before the directory sync.
      // Require a successful write even when the marker already reads back.
      await _commit(root, next, marker, force: cutover > _durableCutover);
      _durableCutover = cutover;
      pending = next;
    });
    final current = pending;
    if (current == null || revision != _revision || !isCurrent()) return;
    final enabled = current.choice != _Choice.off;
    if (!await admit(enabled, current.terminal, revision)) return;
    if (!isCurrent() || !isCurrentRevision(revision)) return;
    await _enqueue((root, marker) async {
      if (!isCurrent() || revision != _revision || marker != current) return;
      await _commit(root, (
        choice: enabled ? _Choice.on : _Choice.off,
        terminal: false,
      ), marker);
      _settledCutover = cutover;
    });
  }

  Future<void> _enqueue(Future<void> Function(String, _Marker?) action) {
    final next = _queue.then<void>((_) async {
      try {
        final root = await _resolveRoot();
        await action(root, await _readMarker(root));
      } on Object {
        AppLogger.instance.event(LogEvents.apiHermesPreviewDegraded);
      }
    });
    return _queue = next;
  }

  Future<void> _commit(
    String root,
    _Marker next,
    _Marker? previous, {
    bool force = false,
  }) async {
    if (!force && next == previous) return;
    await _replace(
      root,
      '${next.choice.name}\n${next.terminal ? 'terminal' : 'none'}\n',
    );
  }
}

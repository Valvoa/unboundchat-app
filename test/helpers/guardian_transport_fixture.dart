// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:unboundchat/services/agent/code/code_sandbox_process_owner.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/playwright_code_sandbox.dart';

import '../unit/services/agent/code/fixed_pdf_native_test.dart'
    show captureOwner;

/// Controlled child program under the unchanged production guardian and caps.
class GuardianTransportFixture {
  GuardianTransportFixture._(this.root, this.node);

  final Directory root;
  final String node;
  final _runs = <ObservedTransportRun<dynamic>>[];
  CodeSandboxProcessOwner? owner;
  final _ready = Completer<void>();

  static Future<GuardianTransportFixture> create(
    String node,
    String prefix,
    String Function(Directory root) script,
  ) async {
    final root = await Directory.systemTemp.createTemp(prefix);
    try {
      await File(
        '${Directory.current.path}/linux/browser/code_process_owner.mjs',
      ).copy('${root.path}/code_process_owner.mjs');
      await File('${root.path}/sandbox.mjs').writeAsString(script(root));
      return GuardianTransportFixture._(root, node);
    } on Object {
      await root.delete(recursive: true);
      rethrow;
    }
  }

  PlaywrightCodeSandbox get sandbox => PlaywrightCodeSandbox(
    paths: PlaywrightCodePaths(
      node: node,
      helper: '${root.path}/sandbox.mjs',
      chromium: 'unused-no-browser',
    ),
    onOwnerReady: (original) async {
      if (owner != null) throw StateError('transport_fixture_extra_owner');
      owner = original;
      await captureOwner(original);
      _ready.complete();
    },
  );

  ObservedTransportRun<T> observe<T>(Future<T> original) {
    final run = ObservedTransportRun<T>(original);
    _runs.add(run);
    return run;
  }

  /// Child-entry observation starts after genuine guardian admission/capture.
  Future<void> waitForFile(File file, ObservedTransportRun<dynamic> run) async {
    await Future.any([_ready.future, run._joined]);
    final clock = Stopwatch()..start();
    while (!await file.exists()) {
      if (run.settled) {
        await run.value;
        throw StateError('transport_child_exited_before_entry');
      }
      if (clock.elapsed >= const Duration(seconds: 3)) {
        throw StateError('controlled_helper_start_failed');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// The caller releases any deliberately held RPC before leaving this scope.
  Future<T> use<T>(Future<T> Function() body) async {
    Object? primary;
    StackTrace? primaryStack;
    T? result;
    try {
      result = await body();
    } on Object catch (error, stack) {
      primary = error;
      primaryStack = stack;
    }
    final failures = <Object>[];
    var unknownDebt = false;
    void retainDebt(Object? error) {
      if (error is! CodeNativeCleanupDebt) return;
      final original = error.owner;
      if (original is CodeSandboxProcessOwner) {
        owner ??= original;
      } else {
        unknownDebt = true;
      }
    }

    retainDebt(primary);
    var retired = owner == null && !unknownDebt;
    Future<void> joinOwner() async {
      try {
        await owner?.close();
        await owner?.actualRetirement;
        retired = !unknownDebt;
      } on Object catch (error) {
        retired = false;
        failures.add(error);
      }
    }

    final admittedAtExit = owner;
    await joinOwner();
    for (final run in _runs) {
      await run._joined;
      retainDebt(run.failure);
      if (!run._observed && run.failure != null) failures.add(run.failure!);
    }
    // Admission may finish while a failed setup's original run is joining.
    if (owner != admittedAtExit) await joinOwner();
    if (unknownDebt) retired = false;
    // Unknown physical retirement retains the exact fixture and receipt.
    if (retired) {
      try {
        await root.delete(recursive: true);
      } on Object catch (error) {
        failures.add(error);
      }
    }
    if (primary != null && failures.isEmpty) {
      Error.throwWithStackTrace(primary, primaryStack!);
    }
    if (primary != null) failures.insert(0, primary);
    if (failures.isNotEmpty) throw GuardianTransportCleanupFailure(failures);
    return result as T;
  }
}

/// Observes the original run immediately, including during setup and cleanup.
class ObservedTransportRun<T> {
  ObservedTransportRun(Future<T> original) {
    _joined = original.then<void>(
      (value) {
        _value = value;
        settled = true;
      },
      onError: (Object error, StackTrace stack) {
        failure = error;
        _stack = stack;
        settled = true;
      },
    );
  }

  late final Future<void> _joined;
  T? _value;
  Object? failure;
  StackTrace? _stack;
  bool settled = false;
  bool _observed = false;

  Future<T> get value async {
    _observed = true;
    await _joined;
    if (failure != null) Error.throwWithStackTrace(failure!, _stack!);
    return _value as T;
  }
}

class GuardianTransportCleanupFailure implements Exception {
  GuardianTransportCleanupFailure(this.failures);
  final List<Object> failures;
}

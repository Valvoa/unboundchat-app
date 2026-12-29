// SPDX-License-Identifier: MIT
part of 'skill_package_io.dart';

/// Starts a paused worker owned solely by the requesting import.
/// A supplied spawner must preserve pause and deliver error/exit notifications.
typedef SkillImportWorkerSpawner =
    Future<Isolate> Function(
      void Function(Object?) entryPoint,
      Object? message,
      SendPort errors,
      SendPort exits,
    );

Future<Isolate> _spawnSkillImportWorker(
  void Function(Object?) entryPoint,
  Object? message,
  SendPort errors,
  SendPort exits,
) => Isolate.spawn<Object?>(
  entryPoint,
  message,
  paused: true,
  onError: errors,
  onExit: exits,
  errorsAreFatal: true,
  debugName: 'skill-package-import',
);

/// Cancels the import worker associated with a transfer or its owner.
final class SkillImportCancellation {
  final Set<void Function()> _listeners = {};
  bool _cancelled = false;

  /// Whether cancellation has already been requested.
  bool get isCancelled => _cancelled;

  /// Idempotently stops any active import listening to this token.
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in _listeners.toList(growable: false)) {
      listener();
    }
    _listeners.clear();
  }
}

/// An import was abandoned by its owner before it completed.
final class SkillImportCancelledException implements Exception {
  /// Creates the value reported when an owner cancels its import.
  const SkillImportCancelledException();

  @override
  String toString() => 'Skill import cancelled.';
}

bool _isSkillZip(Uint8List bytes) =>
    bytes.length >= 4 &&
    bytes[0] == 0x50 &&
    bytes[1] == 0x4b &&
    bytes[2] == 0x03 &&
    bytes[3] == 0x04;

Future<SkillPackage> _importSkillInWorker(
  Uint8List bytes, {
  SkillImportCancellation? cancellation,
  required Duration deadline,
  required SkillImportWorkerSpawner spawner,
}) async {
  if (cancellation?.isCancelled ?? false) {
    throw const SkillImportCancelledException();
  }
  final elapsed = Stopwatch()..start();
  if (deadline <= Duration.zero) {
    throw TimeoutException('Skill import deadline exceeded.');
  }
  final zip = _isSkillZip(bytes);
  if (zip) {
    // Bound compressed bytes and central metadata before transferring ownership
    // to a worker. No entry content is decoded on the caller's isolate.
    _preflightSkillZip(bytes);
  } else if (bytes.length > 1048576) {
    throw const FormatException('Skill file is too large.');
  }
  if (elapsed.elapsed >= deadline) {
    throw TimeoutException('Skill import deadline exceeded.');
  }
  final transferred = TransferableTypedData.fromList([bytes]);
  return _runSkillImportWorker(
    _SkillImportRequest.bytes(transferred, zip),
    cancellation: cancellation,
    deadline: deadline - elapsed.elapsed,
    spawner: spawner,
  );
}

final class _SkillImportRequest {
  const _SkillImportRequest.bytes(this.bytes, this.zip) : folder = null;
  const _SkillImportRequest.folder(this.folder) : bytes = null, zip = false;
  final TransferableTypedData? bytes;
  final bool zip;
  final String? folder;
}

Future<SkillPackage> _runSkillImportWorker(
  _SkillImportRequest request, {
  SkillImportCancellation? cancellation,
  required Duration deadline,
  required SkillImportWorkerSpawner spawner,
}) async {
  if (cancellation?.isCancelled ?? false) {
    throw const SkillImportCancelledException();
  }
  if (deadline <= Duration.zero) {
    throw TimeoutException('Skill import deadline exceeded.');
  }
  final elapsed = Stopwatch()..start();
  final replies = ReceivePort();
  final errors = ReceivePort();
  // Store errors as values: cancellation during spawn cannot produce an
  // unhandled Future error before the await on that spawn has returned.
  final result = Completer<Object>();
  final exited = Completer<void>();
  void finish(Object value) {
    if (!result.isCompleted) result.complete(value);
  }

  void cancel() => finish(const SkillImportCancelledException());
  // Result and exit share one ordered mailbox. Isolate.exit transfers the
  // final package before the null exit notification, without copying its graph.
  final replySubscription = replies.listen((dynamic message) {
    if (message == null) {
      if (!exited.isCompleted) exited.complete();
      finish(const FormatException('Skill import worker stopped.'));
    } else if (message is SkillPackage) {
      finish(message);
    } else {
      finish(const FormatException('Invalid skill package.'));
    }
  });
  final errorSubscription = errors.listen((dynamic _) {
    finish(const FormatException('Skill import worker failed.'));
  });
  cancellation?._listeners.add(cancel);
  final timer = Timer(
    deadline - elapsed.elapsed,
    () => finish(TimeoutException('Skill import deadline exceeded.')),
  );
  Isolate? worker;
  var closed = false;
  late final Object value;
  try {
    // Observed even after the caller stops waiting: a delayed startup owns no
    // live ports after cleanup, and its late handle is killed without resuming.
    if (elapsed.elapsed >= deadline) {
      finish(TimeoutException('Skill import deadline exceeded.'));
    }
    if (!result.isCompleted) {
      unawaited(
        spawner(
              _skillImportWorker,
              (replies.sendPort, request),
              errors.sendPort,
              replies.sendPort,
            )
            .then<void>(
              (handle) {
                if (closed) {
                  handle.kill(priority: Isolate.immediate);
                  return;
                }
                worker = handle;
                if (result.isCompleted) {
                  handle.kill(priority: Isolate.immediate);
                } else if (handle.pauseCapability case final capability?) {
                  handle.resume(capability);
                } else {
                  handle.kill(priority: Isolate.immediate);
                  finish(
                    const FormatException(
                      'Skill import worker was not paused.',
                    ),
                  );
                }
              },
              onError: (Object error, StackTrace stackTrace) {
                AppLogger.instance.event(
                  error is TimeoutException
                      ? LogEvents.agentRuntimeObservationTimedOut
                      : LogEvents.agentRuntimeObservationDegraded,
                  fields: asyncFailureFields(
                    error,
                    source: 'skill_import_worker',
                    operation: 'run_skill_import_worker',
                    category: 'agent',
                  ),
                );

                if (!closed) {
                  finish(const FormatException('Skill import startup failed.'));
                }
              },
            )
            .onError((Object error, StackTrace stackTrace) {
              AppLogger.instance.event(
                error is TimeoutException
                    ? LogEvents.agentRuntimeObservationTimedOut
                    : LogEvents.agentRuntimeObservationDegraded,
                fields: asyncFailureFields(
                  error,
                  source: 'skill_import_worker',
                  operation: 'run_skill_import_worker',
                  category: 'agent',
                ),
              );

              if (!closed) {
                finish(const FormatException('Skill import startup failed.'));
              }
            }),
      );
    }
    value = await result.future;
  } finally {
    closed = true;
    timer.cancel();
    cancellation?._listeners.remove(cancel);
    worker?.kill(priority: Isolate.immediate);
    if (worker != null) {
      await exited.future.timeout(const Duration(seconds: 1), onTimeout: () {});
    }
    await replySubscription.cancel();
    await errorSubscription.cancel();
    replies.close();
    errors.close();
  }
  if (cancellation?.isCancelled ?? false) {
    throw const SkillImportCancelledException();
  }
  if (value is SkillPackage) return value;
  throw value;
}

Future<void> _skillImportWorker(Object? message) async {
  final (reply, request) = message as (SendPort, _SkillImportRequest);
  try {
    final SkillPackage package;
    if (request.folder != null) {
      package = await _readSkillFolder(Directory(request.folder!));
    } else {
      final bytes = request.bytes!.materialize().asUint8List();
      package = request.zip
          ? const SkillPackageIo().importZip(bytes)
          : SkillPackage.fromSkillMd(utf8.decode(bytes));
    }
    Isolate.exit(reply, package);
    // log-hygiene: ignore sanitized failure is delivered to the awaiting import caller
  } catch (error) {
    // YAML, codec and file-system exceptions can embed private text or paths.
    // The receiving caller reports this sanitized failure in its existing flow.
    Isolate.exit(reply, false);
  }
}

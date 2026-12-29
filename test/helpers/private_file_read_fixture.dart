// SPDX-License-Identifier: MIT
part of '../unit/services/storage/private_file_read_leases_test.dart';

const _guest = LocalDataIdentity.guest();
const _key = '1111111111111111111111111111111111111111111111111111111111111111';
const _wrongKey =
    '2222222222222222222222222222222222222222222222222222222222222222';
Matcher _code(String value) => throwsA(
  isA<PrivateFileException>().having(
    (error) => error.errorCode,
    'errorCode',
    value,
  ),
);

PrivateFileConsumerPath _missingNativePath(Directory root) =>
    PrivateFileConsumerPath(
      plaintextPath: '${root.path}/missing/plain',
      ownershipLockPath: '${root.path}/missing/slot.lock',
      authority: const PrivateFileConsumerAuthority(
        ownerNamespace: 'guest',
        operationId: 'startup-error',
        leaseId: 'consumer_0_startup-error',
        processNonce: 'fixture-nonce',
        graphGeneration: 1,
        objectId: 'fixture-object',
        revision: 1,
        logicalLength: 0,
      ),
    );

class _Bootstrap extends SecureStorageService {
  String? value;
  @override
  Future<String?> readPrivateFileBootstrap() async => value;
  @override
  Future<void> writePrivateFileBootstrap(String text) async {
    value = text;
  }

  @override
  Future<void> deletePrivateFileBootstrap() async {
    value = null;
  }
}

class _ObservedCalls extends PrivateFileNativeCalls {
  _ObservedCalls(
    super.handle,
    this.observe, {
    this.holdRead,
    this.holdClose,
    this.holdFlush,
    this.partialWriteFailure = false,
    this.unknownClose = false,
  });
  final void Function(int count, bool replay) observe;
  final (Completer<void>, Completer<void>)? holdRead;
  final (Completer<void>, Completer<void>)? holdClose;
  final (Completer<void>, Completer<void>)? holdFlush;
  final bool partialWriteFailure;
  final bool unknownClose;
  bool replay = false;
  bool heldRead = false;
  bool heldClose = false;
  int closeCalls = 0;
  @override
  Future<void> seek(int offset) async {
    await super.seek(offset);
    replay = true;
  }

  @override
  Future<Uint8List> read(int count) async {
    final bytes = await super.read(count);
    observe(bytes.length, replay);
    if (replay && !heldRead && holdRead != null) {
      heldRead = true;
      holdRead!.$1.complete();
      await holdRead!.$2.future;
    }
    return bytes;
  }

  @override
  Future<void> write(Uint8List bytes) async {
    if (partialWriteFailure) {
      await handle.writeFrom(bytes, 0, bytes.length > 7 ? 7 : bytes.length);
      throw const FileSystemException(
        'Synthetic partial native write',
        null,
        OSError('fixture', 28),
      );
    }
    await super.write(bytes);
  }

  @override
  Future<void> flush() async {
    await super.flush();
    if (holdFlush != null) {
      holdFlush!.$1.complete();
      await holdFlush!.$2.future;
    }
  }

  @override
  Future<void> close() async {
    closeCalls++;
    await super.close();
    if (!heldClose && holdClose != null) {
      heldClose = true;
      holdClose!.$1.complete();
      await holdClose!.$2.future;
    }
    if (unknownClose) {
      throw const FileSystemException('Synthetic native close receipt lost');
    }
  }
}

class _NativeSession implements PrivateFileConsumerSession {
  _NativeSession(
    this.manifestFile, {
    this.waitBeforeAcquire = false,
    this.failStop = false,
    this.truncateBeforeStart = false,
    this.childScript = 'test/fixtures/private_file_native_consumer_child.dart',
    this.childExecutable = 'dart',
  });
  final File manifestFile;
  final bool waitBeforeAcquire;
  final bool failStop;
  final bool truncateBeforeStart;
  final String childScript;
  final String childExecutable;
  final opened = Completer<void>();
  final ready = Completer<void>();
  Process? process;
  PrivateFileConsumerPath? received;
  Future<void>? _starting;
  final _finished = Completer<void>();
  final _spawned = Completer<Process?>();
  final _retired = Completer<void>();
  Object? observedStartupFailure;
  Object? observedSessionFailure;
  Future<void>? _stopping;
  final List<String> observations = [];
  int stderrBytes = 0;
  int totalStderrBytes = 0;
  int buildHookProgressBytes = 0;
  int ownedAcknowledgements = 0;
  int nativeReadAcknowledgements = 0;
  @override
  Future<void> start(PrivateFileConsumerPath path) =>
      _starting ??= _start(path);
  Future<void> _start(PrivateFileConsumerPath path) async {
    received = path;
    final a = path.authority;
    try {
      if (truncateBeforeStart) {
        await File(path.plaintextPath).writeAsBytes([1]);
      }
      process = await Process.start(childExecutable, [
        'run',
        childScript,
        jsonEncode({
          'manifest': manifestFile.path,
          'plain': path.plaintextPath,
          'lock': path.ownershipLockPath,
          'namespace': a.ownerNamespace,
          'operation': a.operationId,
          'lease': a.leaseId,
          'nonce': a.processNonce,
          'generation': a.graphGeneration,
          'object': a.objectId,
          'revision': a.revision,
          'length': a.logicalLength,
          'waitBeforeAcquire': waitBeforeAcquire,
        }),
      ]);
    } catch (error, stackTrace) {
      _spawned.complete(null);
      _retired.complete();
      final failure = StateError('Native fixture stage=process-start: $error');
      observedStartupFailure = failure;
      if (waitBeforeAcquire && !ready.isCompleted) ready.completeError(failure);
      opened.completeError(failure, stackTrace);
      return await opened.future;
    }
    _spawned.complete(process!);
    // Dart's real native-assets launcher may emit this exact progress token
    // without a newline. Count it separately; every other compiler/runtime
    // diagnostic remains unexpected, and actual child exit is still checked.
    // This process only handles synthetic fixtures. Keep its bounded stderr
    // so an uncaught startup error is no longer reduced to a bare exit code.
    final diagnostics = <int>[];
    final progress = utf8.encode('Running build hooks...');
    var matchedProgressBytes = 0;
    final errors = process!.stderr
        .fold<int>(0, (count, bytes) {
          diagnostics.addAll(bytes.take(8192 - diagnostics.length));
          for (final byte in bytes) {
            if (byte == progress[matchedProgressBytes]) {
              matchedProgressBytes++;
              if (matchedProgressBytes == progress.length) {
                buildHookProgressBytes += progress.length;
                matchedProgressBytes = 0;
              }
            } else {
              matchedProgressBytes = 0;
            }
          }
          return count + bytes.length;
        })
        .then<void>((count) {
          totalStderrBytes = count;
          stderrBytes = count - buildHookProgressBytes;
        });
    final output = process!.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .forEach((line) {
          observations.add(line);
          if (line == 'ready' && !ready.isCompleted) ready.complete();
          if (line.startsWith('native:')) nativeReadAcknowledgements++;
          if (line == 'owned') {
            ownedAcknowledgements++;
            if (!opened.isCompleted) opened.complete();
          }
        });
    unawaited(() async {
      final code = await process!.exitCode;
      await errors;
      await output;
      final failures = observations.where(
        (line) => line.startsWith('failure:'),
      );
      final stages = observations.where((line) => line.startsWith('stage:'));
      final stage = failures.isNotEmpty
          ? failures.last.substring(8)
          : stages.isNotEmpty
          ? stages.last.substring(6)
          : 'dart-launch';
      StateError failure(String outcome) => StateError(
        'Native fixture $outcome ($code); stage=$stage; '
        'observations=$observations; '
        'stderr=${utf8.decode(diagnostics, allowMalformed: true)}',
      );
      if (waitBeforeAcquire && !ready.isCompleted) {
        ready.completeError(failure('refused'));
      }
      if (!opened.isCompleted) {
        opened.completeError(failure('refused'));
      }
      _retired.complete();
      if (!_finished.isCompleted) {
        if (code == 0) {
          _finished.complete();
        } else {
          _finished.completeError(failure('exited'));
        }
      }
    }());
    // Observe terminal failure from process admission immediately as well.
    unawaited(
      _finished.future.then<void>(
        (_) {},
        onError: (Object error) {
          observedSessionFailure = error;
          observations.add('exit-failed');
        },
      ),
    );
    await opened.future;
  }

  void admit() => process!.stdin.writeln('admit');
  @override
  Future<void> get settled => _finished.future;
  @override
  Future<void> stopAndJoin() => _stopping ??= _stopAndJoin();
  Future<void> _stopAndJoin() async {
    if (_starting == null) return;
    // Join Process.start before signaling, even if owner close beats startup.
    final child = await _spawned.future;
    if (child != null && !_retired.isCompleted) child.stdin.writeln('stop');
    final outcome = await _starting!.then<Object?>(
      (_) => null,
      onError: (Object error) => error,
    );
    observedStartupFailure = outcome;
    // Actual child process exit releases its read handle and kernel slot lock.
    // A failed startup is still visible on start's original future, while this
    // independent retirement proof permits cleanup of a known refused session.
    await _retired.future;
    if (failStop) throw StateError('Synthetic native stop receipt failure');
  }

  Future<void> forceRetire() async {
    if (_starting == null) return;
    final child = await _spawned.future;
    child?.kill();
    if (child != null) {
      await child.exitCode;
      await _retired.future;
    }
  }
}

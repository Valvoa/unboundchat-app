// SPDX-License-Identifier: MIT
part of 'backup_encryption_service.dart';

final class _BackupCryptoJob {
  _BackupCryptoJob.encrypt(
    this.source,
    this.target,
    this.key,
    this.prefix,
    this.nonce,
  ) : input = null,
      start = 0,
      size = 0;
  _BackupCryptoJob.decrypt(
    this.input,
    this.target,
    this.key,
    this.prefix,
    this.nonce,
    this.start,
    this.size,
  ) : source = null;
  final BackupArchiveSource? source;
  final File? input;
  final File target;
  final Uint8List key;
  final Uint8List? prefix;
  final Uint8List? nonce;
  final int start;
  final int size;
}

Future<void> _runBackupCryptoWorker(
  _BackupCryptoJob job,
  void Function()? check,
) async {
  check?.call();
  final events = ReceivePort();
  SendPort? cancellation;
  Object? stopped;
  StackTrace? stoppedStack;
  void poll() {
    if (stopped != null) return;
    try {
      check?.call();
      // log-hygiene: ignore _runBackupCryptoWorker rethrows after joining; public create/restore reports the typed failure
    } catch (error, stack) {
      stopped = error;
      stoppedStack = stack;
      cancellation?.send(true);
    }
  }

  final listener = events.listen((message) {
    if (message is SendPort) {
      cancellation = message;
      if (stopped != null) cancellation!.send(true);
    }
    poll();
  });
  final timer = Timer.periodic(const Duration(milliseconds: 10), (_) => poll());
  final port = events.sendPort;
  var complete = false;
  try {
    // Capture only the sendable job and port, never a UI service or callback.
    final result = await _startBackupCryptoJob(job, port);
    BackupBuffers.recordWorker(result.$1, result.$2);
    if (stopped != null) Error.throwWithStackTrace(stopped!, stoppedStack!);
    if (result.$3 != null) Error.throwWithStackTrace(result.$3!, result.$4!);
    check?.call();
    complete = true;
  } finally {
    timer.cancel();
    await listener.cancel();
    events.close();
    if (!complete && await job.target.exists()) await job.target.delete();
  }
}

// Keep this closure in its own scope. Dart closures share their enclosing
// context, which would otherwise capture the owner's unsendable UI callback.
Future<(int, int, Object?, StackTrace?)> _startBackupCryptoJob(
  _BackupCryptoJob job,
  SendPort port,
) => Isolate.run(() => _executeBackupCryptoJob(job, port));

Future<(int, int, Object?, StackTrace?)> _executeBackupCryptoJob(
  _BackupCryptoJob job,
  SendPort events,
) async {
  final cancel = ReceivePort();
  var cancelled = false;
  final listener = cancel.listen((_) => cancelled = true);
  events.send(cancel.sendPort);
  void check() {
    if (cancelled) {
      throw const BackupException(
        'Backup cancelled',
        BackupErrorType.cancelled,
      );
    }
  }

  final key = SecretKeyData(job.key, overwriteWhenDestroyed: true);
  Object? failure;
  StackTrace? failureStack;
  try {
    final service = BackupEncryptionService();
    if (job.source != null) {
      Stream<List<int>> envelope() async* {
        yield job.prefix!;
        var index = 0;
        var total = 0;
        BackupBuffers.acquire(3 * _archiveChunkBytes);
        try {
          await for (final bytes in job.source!.open(check: check)) {
            for (
              var offset = 0;
              offset < bytes.length;
              offset += _archiveChunkBytes
            ) {
              check();
              final end = (offset + _archiveChunkBytes < bytes.length)
                  ? offset + _archiveChunkBytes
                  : bytes.length;
              final plain = bytes is Uint8List
                  ? Uint8List.sublistView(bytes, offset, end)
                  : bytes.sublist(offset, end);
              final record = _recordPrefix(index, plain.length, false);
              final box = await service._aesGcm.encrypt(
                plain,
                secretKey: key,
                nonce: _recordNonce(job.nonce!, index),
                aad: [...job.prefix!, ...record],
              );
              yield record;
              yield box.cipherText;
              yield box.mac.bytes;
              total += plain.length;
              index++;
              // Progress is value-free. It also prompts the owner to check its
              // cancellation and identity fence without sending payload bytes.
              events.send(null);
            }
          }
          check();
          final record = _recordPrefix(index, 8, true);
          final box = await service._aesGcm.encrypt(
            _recordTotal(total),
            secretKey: key,
            nonce: _recordNonce(job.nonce!, index),
            aad: [...job.prefix!, ...record],
          );
          yield record;
          yield box.cipherText;
          yield box.mac.bytes;
        } finally {
          BackupBuffers.release(3 * _archiveChunkBytes);
        }
      }

      await BackupBlob.writeStream(envelope(), job.target, check: check);
    } else {
      final input = await job.input!.open();
      try {
        await input.setPosition(job.start);
        Future<Uint8List> read(int length) async {
          check();
          final bytes = await input.read(length);
          if (bytes.length != length) throw _truncatedBackup();
          events.send(null);
          return bytes;
        }

        if (job.prefix != null) {
          await BackupBlob.writeStream(
            service._decryptRecords(
              key,
              job.prefix!,
              job.nonce!,
              read,
              () async =>
                  await input.position() == job.size &&
                  (await input.read(1)).isEmpty,
            ),
            job.target,
            check: check,
          );
        } else {
          final nonce = await read(BackupEncryptionService._nonceLength);
          final start = await input.position();
          if (job.size - start < 16) throw _truncatedBackup();
          await input.setPosition(job.size - 16);
          final tag = Mac(await read(16));
          await service._decryptLegacyGcm(
            job.input!,
            job.target,
            key,
            nonce,
            tag,
            start,
            job.size - 16,
            check,
          );
        }
      } finally {
        await input.close();
      }
    }
  } catch (error, stack) {
    // Return the error only after the worker's file handles and partial output
    // have settled. The owner reports it through the public result.
    failure = error;
    failureStack = stack;
  } finally {
    key.destroy();
    job.key.fillRange(0, job.key.length, 0);
    await listener.cancel();
    cancel.close();
  }
  return (
    BackupBuffers.workerPeakBytes,
    Isolate.current.hashCode,
    failure,
    failureStack,
  );
}

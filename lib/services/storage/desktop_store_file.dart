// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/errors/exceptions.dart';
import '../../core/local_data/set_aside_file_io.dart';
import '../../core/storage/owned_file_lock.dart';
import '../byoc/durable_journal_io.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// The queue covers the whole read/modify/publish, including legacy imports.
/// A second process or engine must also own the permanent sibling lock.
final class DesktopStore {
  static final preferences = DesktopStore._('shared_preferences.json');
  static final protected = DesktopStore._('flutter_secure_storage.dat');

  DesktopStore._(this._name);
  final String _name;
  Future<void> _tail = Future.value();

  // One contention window from the first busy lock until startup completes.
  // Even after expiry, always try once so a released lock permits Retry.
  static Stopwatch? startup;

  // A busy owner may be finishing a flush. Wait only for contention, never
  // retry an I/O failure or abandon an outstanding native acquisition.
  Future<OwnedFileLock> _acquire(File lockFile, Stopwatch watch) async {
    const limit = Duration(seconds: 2);
    const step = Duration(milliseconds: 25);
    final wait = startup ?? watch;
    while (true) {
      final owner = await OwnedFileLock.tryAcquire(lockFile);
      if (owner != null) return owner;
      wait.start();
      final remaining = limit - wait.elapsed;
      if (remaining <= Duration.zero) throw const DesktopStoreFailure('busy');
      await Future<void>.delayed(remaining < step ? remaining : step);
    }
  }

  // Follow even a dangling final link after quarantining damaged settings.
  // The target, lock, staging file and archive must share one directory.
  Future<String> _path() async {
    final directory = await getApplicationSupportDirectory();
    var path = p.join(await directory.resolveSymbolicLinks(), _name);
    if (this == preferences) {
      for (var depth = 0; await Link(path).exists(); depth++) {
        if (depth >= 40) throw const DesktopStoreFailure('link_cycle');
        final target = await Link(path).target();
        final file = File(p.join(p.dirname(path), target));
        path = p.join(
          await file.parent.resolveSymbolicLinks(),
          p.basename(file.path),
        );
      }
    }
    return path;
  }

  Future<T> run<T>(
    String operation,
    Future<T> Function(DesktopStoreFile) action,
  ) {
    final watch = Stopwatch()..start();
    final reading = const {'read', 'read_all', 'contains'}.contains(operation);
    void report(DesktopStoreFailure failure) {
      AppLogger.instance.event(
        failure.errorCode == AppErrorCode.secureStorageReadFailed
            ? LogEvents.storageSecureStorageReadFailed
            : reading
            ? LogEvents.storagePrivateReadDegraded
            : LogEvents.storageFileJournalDegraded,
        fields: {
          'source': LogValue.token('desktop_store'),
          'store': LogValue.token(
            this == preferences ? 'preferences' : 'protected',
          ),
          'operation': LogValue.token(operation),
          'reason': LogValue.token(failure.reason),
          if (failure.windowsError case final code?)
            'osErrorCode': LogValue.number(code),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'errorCode': LogValue.errorCode(failure.errorCode),
        },
      );
    }

    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return previous.then((_) async {
      try {
        final path = await _path();
        final OwnedFileLock lock;
        try {
          lock = await _acquire(File('$path.lock'), watch);
        } on FileSystemException catch (error) {
          if (!reading || error is OwnedFileLockSettlementUnknown) rethrow;
          // An atomic replacement leaves a complete snapshot readable even
          // on a read-only volume. No cleanup or legacy migration is allowed.
          report(const DesktopStoreFailure('lock_unavailable'));
          return await action(DesktopStoreFile._(path, readOnly: true));
        }
        try {
          final file = DesktopStoreFile._(path);
          try {
            await Future.wait(file._temporaries.map(file._discard));
            // log-hygiene: ignore report emits one event for all blocked siblings
          } on FileSystemException {
            report(const DesktopStoreFailure('temporary_busy'));
          }
          return await action(file);
        } finally {
          await lock.close();
        }
      } on Object catch (error, stack) {
        // Never propagate paths, platform arguments or a decoder's source.
        final failure = error is DesktopStoreFailure
            ? error
            : const DesktopStoreFailure('io');
        report(failure);
        Error.throwWithStackTrace(failure, stack);
      } finally {
        done.complete();
      }
    });
  }
}

/// Access is scoped to the owning [DesktopStore.run] callback.
final class DesktopStoreFile {
  DesktopStoreFile._(String path, {this.readOnly = false})
    : _live = _file(path);
  final bool readOnly;

  @visibleForTesting
  static File Function(String)? fileForTesting;

  static File _file(String path) => fileForTesting?.call(path) ?? File(path);

  final File _live;
  // One primary name and eight bounded alternatives. Cleanup and creation
  // use the same exact names, so unrelated siblings are never touched.
  Iterable<File> get _temporaries => Iterable.generate(
    9,
    (i) => _file('${_live.path}.tmp${i == 0 ? '' : '.$i'}'),
  );

  Future<void> _discard(File file) async {
    if (readOnly) throw const DesktopStoreFailure('lock_unavailable');
    try {
      await file.delete();
      // log-hygiene: ignore absence is normal, DesktopStore.run reports cleanup failures
    } on PathNotFoundException {
      return;
    }
  }

  Future<Uint8List?> read() async {
    try {
      return await _live.readAsBytes();
      // log-hygiene: ignore absence is normal, DesktopStore.run reports other failures
    } on PathNotFoundException {
      return null;
    }
  }

  Future<void> eraseUnreadable() => _discard(File('${_live.path}.unreadable'));

  Future<void> eraseProtectedArchives() async {
    final prefix = RegExp.escape('${p.basename(_live.path)}.unreadable');
    final archive = RegExp(
      '^$prefix'
      r'(?:\.[0-9]+)?$',
    );
    await for (final entry in _live.parent.list(followLinks: false)) {
      if (archive.hasMatch(p.basename(entry.path))) {
        await _discard(File(entry.path));
      }
    }
  }

  // Never leave an absent file (fresh install) between damage and reset.
  Future<void> setAsidePreferences(Uint8List damaged, Uint8List reset) async {
    if (!readOnly) {
      await _publish(damaged, File('${_live.path}.unreadable'));
      await publish(reset);
    }
    AppLogger.instance.event(
      LogEvents.storagePrivateReadDegraded,
      fields: {
        'source': LogValue.token('desktop_store'),
        'store': LogValue.token('preferences'),
        'reason': LogValue.token('invalid_preferences'),
        'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidFormat),
      },
    );
  }

  // The caller has confirmed Start fresh for this exact generation. A
  // previous recovery copy may be the only way back to an older database.
  Future<void> setAsideProtected() async {
    if (readOnly) throw const DesktopStoreFailure('lock_unavailable');
    final base = '${_live.path}.unreadable';
    var target = base;
    var index = 0;
    while (await FileSystemEntity.type(target, followLinks: false) !=
        FileSystemEntityType.notFound) {
      target = '$base.${++index}';
    }
    await renameSetAsideFile(_live, File(target));
  }

  Future<void> publish(Uint8List bytes) => _publish(bytes, _live);

  Future<void> _publish(Uint8List bytes, File destination) async {
    if (readOnly) throw const DesktopStoreFailure('lock_unavailable');
    for (final temporary in _temporaries) {
      try {
        if (Platform.isLinux) {
          final path = temporary.path;
          await Isolate.run(() => _createPrivate(path));
        } else {
          await temporary.create(exclusive: true);
        }
        // log-hygiene: ignore try another exclusive name, exhaustion is reported
      } on FileSystemException {
        continue;
      }
      try {
        await temporary.writeAsBytes(bytes, flush: true);
        await const DurableJournalIo().publish(temporary, destination);
        return;
      } on Object {
        await _discard(temporary);
        rethrow;
      }
    }
    throw const DesktopStoreFailure('create');
  }

  // Never expose a legacy session under umask-derived group/world access.
  // O_EXCL refuses an existing file or link. fchmod handles stricter umasks.
  static void _createPrivate(String path) {
    final libc = DynamicLibrary.process();
    final open = libc
        .lookupFunction<
          Int Function(Pointer<Utf8>, Int, VarArgs<(Uint32,)>),
          int Function(Pointer<Utf8>, int, int)
        >('open');
    final chmod = libc
        .lookupFunction<Int Function(Int, Uint32), int Function(int, int)>(
          'fchmod',
        );
    final close = libc.lookupFunction<Int Function(Int), int Function(int)>(
      'close',
    );
    const flags = 1 | 0x40 | 0x80 | 0x80000; // WRONLY | CREAT | EXCL | CLOEXEC
    const mode = 0x180; // 0600
    final fd = using(
      (arena) => open(path.toNativeUtf8(allocator: arena), flags, mode),
    );
    if (fd < 0) throw const FileSystemException('Exclusive create failed');
    final result = chmod(fd, mode);
    if (close(fd) != 0 || result != 0) {
      File(path).deleteSync();
      throw const DesktopStoreFailure('permissions');
    }
  }
}

/// Only fixed storage outcomes cross the plugin boundary.
final class DesktopStoreFailure with LoggableError implements Exception {
  const DesktopStoreFailure(this.reason, {this.windowsError});
  final int? windowsError;
  final String reason;
  bool get damaged =>
      reason == 'unreadable_protected' || reason == 'dpapi_bad_data';

  @override
  String get errorCode => damaged || reason == 'dpapi_refused'
      ? AppErrorCode.secureStorageReadFailed
      : AppErrorCode.operationFileSystemFailed;
}

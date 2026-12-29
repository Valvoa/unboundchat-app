// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'boot_pairing_log.dart';
import 'byoc_models.dart';
import 'durable_journal_io.dart';
import 'provisioning_state.dart';

/// Atomic device-local journal. The caller supplies a private account directory
/// and retains its ownership lease for the entire operation. No token, pairing
/// secret, user data, model key or device private key belongs in this file.
final class FileProvisioningStore implements ProvisioningStore {
  FileProvisioningStore(this.file, {this.io = const DurableJournalIo()});
  final DurableJournalIo io;
  final File file;
  static final _busy = <String>{};
  bool _locked = false;

  @override
  Future<T> exclusive<T>(Future<T> Function() action) async {
    final parent = await file.parent.resolveSymbolicLinks();
    final path = '$parent/${file.uri.pathSegments.last}';
    if (!_busy.add(path)) {
      throw const ByocException.conflict(ByocConflict.journalBusy);
    }
    RandomAccessFile? lock;
    try {
      // OS lock also fences a second process. The private parent must exist.
      lock = await File('$path.lock').open(mode: FileMode.append);
      await lock.lock(FileLock.exclusive);
      _locked = true;
      return await action();
    } finally {
      _locked = false;
      try {
        await lock?.close();
      } finally {
        _busy.remove(path);
      }
    }
  }

  @override
  Future<ProvisioningState?> read() async {
    _requireLock();
    if (!await file.exists()) {
      if (await File('${file.path}.next').exists()) {
        throw const ByocException.conflict(ByocConflict.journalOrphanedWrite);
      }
      return null;
    }
    if (await file.length() > 8192) {
      throw const ByocException.conflict(ByocConflict.journalOversized);
    }
    try {
      return ProvisioningState.fromJson(
        jsonDecode(await file.readAsString()) as Map<String, dynamic>,
      );
    } on ByocException {
      rethrow;
    } on Object {
      // The caller sees a stable refusal instead of corrupt journal contents.
      throw const ByocException.conflict(ByocConflict.journalUnreadable);
    }
  }

  @override
  Future<void> save(ProvisioningState state) async {
    _requireLock();
    state.validate();
    final bytes = utf8.encode(jsonEncode(state.toJson()));
    if (bytes.length > 8192) {
      throw const ByocException.conflict(ByocConflict.journalOversized);
    }
    final watch = Stopwatch()..start();
    bootPairingLog('byoc_journal_save', 'started');
    var stage = 'write';
    try {
      final next = File('${file.path}.next');
      final writer = await next.open(mode: FileMode.write);
      try {
        await writer.writeFrom(bytes);
        await writer.flush();
      } finally {
        await writer.close();
      }
      stage = 'publish';
      await io.publish(next, file);
      stage = 'readback';
      // Read-back checks bytes; the publication barrier establishes durability.
      if (await file.readAsString() != utf8.decode(bytes)) {
        throw const ByocException(
          ByocFailure.unknown,
          diagnosis: (
            reason: 'journal_readback_mismatch',
            code: AppErrorCode.byocJournalFailed,
          ),
        );
      }
      bootPairingLog('byoc_journal_save', 'ok', elapsed: watch.elapsed);
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiProviderFailed,
        fields: {
          'operation': LogValue.token('byoc_journal_save'),
          'stage': LogValue.token(stage),
          'causeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.byocJournalFailed),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      if (error is ByocException) rethrow;
      // A rename may have completed: never claim a known rollback or retry it.
      throw const ByocException(
        ByocFailure.unknown,
        diagnosis: (
          reason: 'journal_publication_unknown',
          code: AppErrorCode.byocJournalFailed,
        ),
      );
    }
  }

  void _requireLock() {
    if (!_locked) {
      throw const ByocException.conflict(ByocConflict.journalLockRequired);
    }
  }
}

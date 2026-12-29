// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../../core/local_data/local_data_identity.dart';
import '../../../services/byoc/file_provisioning_store.dart';
import '../../../services/byoc/boot_pairing_log.dart';
import '../../../services/byoc/provisioning_state.dart';

/// A private journal pinned to the admitted partition. Paid operations retain
/// their receipt writer until the actual result settles, including late writes.
final class AccountProvisioningStore implements ProvisioningStore {
  AccountProvisioningStore({
    required this.identity,
    required this.requireCurrent,
    this.supportDirectory = getApplicationSupportDirectory,
  }) : _generation = _generations[identity.namespace ?? 'guest'] ?? 0;

  final LocalDataIdentity identity;
  final void Function() requireCurrent;
  final Future<Directory> Function() supportDirectory;
  final int _generation;
  FileProvisioningStore? _store;
  static final _generations = <String, int>{};
  static final _leases = <String, Set<Future<void>>>{};
  static final _erasing = <String>{};
  String get _partition => identity.namespace ?? 'guest';

  void _current() {
    requireCurrent();
    if (_generation != (_generations[_partition] ?? 0) ||
        _erasing.contains(_partition)) {
      throw StateError('BYOC journal owner retired');
    }
  }

  @override
  Future<T> exclusive<T>(Future<T> Function() action) async {
    final release = Completer<void>();
    final leases = _leases.putIfAbsent(_partition, () => {});
    leases.add(release.future);
    final watch = Stopwatch()..start();
    bootPairingLog('byoc_journal', 'started');
    try {
      _current();
      var store = _store;
      if (store == null) {
        final support = await supportDirectory();
        _current();
        final directory = _directory(support, identity);
        await directory.create(recursive: true);
        // Mobile roots have the OS sandbox. Desktop Unix also needs an
        // owner-only directory: receipts contain cloud resource metadata.
        if (Platform.isLinux || Platform.isMacOS) {
          final mode = await Process.run('chmod', ['700', directory.path]);
          if (mode.exitCode != 0) {
            throw StateError('BYOC private directory unavailable');
          }
        }
        _current();
        store = _store ??= FileProvisioningStore(
          File(p.join(directory.path, 'provisioning.json')),
        );
      }
      final result = await store.exclusive(() {
        // Lock acquisition itself awaits I/O. Only admission is fenced;
        // writes already admitted must settle before erasure can proceed.
        _current();
        return action();
      });
      bootPairingLog('byoc_journal', 'ok', elapsed: watch.elapsed);
      return result;
    } on Object catch (error) {
      bootPairingLog(
        'byoc_journal',
        'failed',
        error: error,
        elapsed: watch.elapsed,
      );
      rethrow;
    } finally {
      release.complete();
      leases.remove(release.future);
      if (leases.isEmpty && identical(_leases[_partition], leases)) {
        _leases.remove(_partition);
      }
    }
  }

  @override
  Future<ProvisioningState?> read() => _store!.read();

  @override
  Future<void> save(ProvisioningState state) => _store!.save(state);
}

Directory _directory(Directory support, LocalDataIdentity identity) =>
    Directory(
      identity.isGuest
          ? p.join(support.path, 'byoc', 'guest')
          : p.join(support.path, 'byoc', 'accounts', identity.namespace!),
    );

/// Partition retirement joins paid operations first; the journal additionally
/// fences every old handle and joins its own admitted I/O before deletion.
/// Guest has an explicit directory; existing account paths stay unchanged.
Future<void> eraseByocAccountJournal(LocalDataIdentity identity) async {
  final watch = Stopwatch()..start();
  bootPairingLog('byoc_journal_erase', 'started');
  final partition = identity.namespace ?? 'guest';
  var admitted = false;
  try {
    if (!AccountProvisioningStore._erasing.add(partition)) {
      throw StateError('BYOC journal erasure already active');
    }
    admitted = true;
    AccountProvisioningStore._generations[partition] =
        (AccountProvisioningStore._generations[partition] ?? 0) + 1;
    await Future.wait(
      AccountProvisioningStore._leases[partition]?.toList() ?? [],
    );
    final support = await getApplicationSupportDirectory();
    final directory = _directory(support, identity);
    if (await directory.exists()) await directory.delete(recursive: true);
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const FileSystemException('BYOC journal erasure failed');
    }
    bootPairingLog('byoc_journal_erase', 'ok', elapsed: watch.elapsed);
  } on Object catch (error) {
    bootPairingLog(
      'byoc_journal_erase',
      'failed',
      error: error,
      elapsed: watch.elapsed,
    );
    rethrow;
  } finally {
    if (admitted) AccountProvisioningStore._erasing.remove(partition);
  }
}

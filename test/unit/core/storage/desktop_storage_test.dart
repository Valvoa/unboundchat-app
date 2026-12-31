// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_windows/flutter_secure_storage_windows.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_windows/path_provider_windows.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_windows/shared_preferences_windows.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/desktop_preferences.dart';
import 'package:unboundchat/services/storage/desktop_store_file.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import 'package:unboundchat/services/storage/windows_data_protection.dart';
import 'package:unboundchat/services/storage/windows_secure_store.dart';

import '../../../helpers/native_file_delegate.dart';

const _options = {'useBackwardCompatibility': 'false'};
const _sentinel = 'synthetic-private-value';

final class _Support extends PathProviderWindows {
  _Support(this.directory);
  final Directory directory;
  @override
  Future<String> getApplicationSupportPath() async => directory.path;
  @override
  Future<String> getApplicationDocumentsPath() async => directory.path;
  @override
  Future<String> getTemporaryPath() async => directory.path;
}

/// Only opaque handles cross the simulated DPAPI boundary.
final class _Protection extends WindowsDataProtection {
  final blobs = <int, Uint8List>{};
  int? refusal;

  @override
  Uint8List protect(Uint8List bytes) {
    final id = blobs.length + 1;
    blobs[id] = Uint8List.fromList(bytes);
    return Uint8List.fromList([id, 0, 0, 0]);
  }

  @override
  Uint8List unprotect(Uint8List bytes) {
    if (refusal case final code?) {
      throw WindowsDataProtection.decryptionFailure(code);
    }
    return Uint8List.fromList(blobs[bytes.first]!);
  }
}

enum _Stage {
  create,
  truncate,
  partial,
  written,
  flush,
  close,
  rename,
  published,
}

class _StopFile extends NativeFileDelegate {
  _StopFile(super.native, this.stop, {this.killMarker});
  final File? killMarker;
  final _Stage stop;
  bool reached = false;
  int? modeAtFirstByte;

  void _step(_Stage stage) {
    if (stage == stop) {
      reached = true;
      throw const FileSystemException('interrupted');
    }
  }

  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) async {
    await native.create(exclusive: exclusive);
    return this;
  }

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    modeAtFirstByte = (await native.stat()).mode & 0x1ff;
    _step(_Stage.create);
    expect(latin1.decode(bytes), isNot(contains(_sentinel)));
    final handle = await native.open(mode: mode);
    try {
      _step(_Stage.truncate);
      final half = bytes.length ~/ 2;
      await handle.writeFrom(bytes, 0, half);
      _step(_Stage.partial);
      await handle.writeFrom(bytes, half);
      _step(_Stage.written);
      if (flush) {
        await handle.flush();
        if (killMarker case final marker?) {
          marker.writeAsStringSync('ready', flush: true);
          try {
            Process.killPid(pid, ProcessSignal.sigkill);
          } finally {
            marker.deleteSync(); // A real process kill cannot reach this.
          }
        }
        _step(_Stage.flush);
      }
    } finally {
      await handle.close();
    }
    _step(_Stage.close);
    return this;
  }

  @override
  Future<File> rename(String newPath) async {
    _step(_Stage.rename);
    final file = await native.rename(newPath);
    _step(_Stage.published);
    return file;
  }
}

Future<T> _withFile<T>(_StopFile file, Future<T> Function() body) {
  DesktopStoreFile.fileForTesting = (path) =>
      path == file.path ? file : File(path);
  return body().whenComplete(() => DesktopStoreFile.fileForTesting = null);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const stage = String.fromEnvironment('PROBE_STAGE');
  if (stage.isNotEmpty) {
    test('Windows storage $stage', () => _probe(stage));
    return;
  }
  late File prefs, secure;
  late _Protection protection;
  late WindowsSecureStore store;
  late List<String> logs;
  final failure = throwsA(isA<DesktopStoreFailure>());
  setUp(() async {
    final root = await Directory.systemTemp.createTemp('desktop-storage-');
    final directory = Directory(await root.resolveSymbolicLinks());
    prefs = File(p.join(directory.path, 'shared_preferences.json'));
    secure = File(p.join(directory.path, 'flutter_secure_storage.dat'));
    final original = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Support(directory);
    AppDirectories.clearCache();
    addTearDown(AppDirectories.clearCache);
    protection = _Protection();
    store = WindowsSecureStore(protection: protection);
    SharedPreferences.setMockInitialValues({});
    DesktopPreferences.register();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(() {
      AppLogger.instance.clearSessionSink();
      PathProviderPlatform.instance = original;
      root.deleteSync(recursive: true);
    });
  });
  const lost = {'flutter.desktop_settings_lost_v1': true};
  test('lost settings distinguish damage from a clean install', () async {
    expect(await DesktopPreferences().getAll(), isEmpty);
    expect(prefs.existsSync(), isFalse);
    prefs.writeAsStringSync('{}');
    expect(await DesktopPreferences().getAll(), isEmpty);
    for (final damaged in [
      <int>[],
      [123],
      [255],
    ]) {
      prefs.writeAsBytesSync(damaged);
      expect(await DesktopPreferences().getAll(), lost);
      expect(jsonDecode(prefs.readAsStringSync()), lost);
      expect(await DesktopPreferences().getAll(), lost);
      expect(File('${prefs.path}.unreadable').readAsBytesSync(), damaged);
    }
  });

  test('lost settings remain restrictive without a writable lock', () async {
    prefs.createSync();
    Directory('${prefs.path}.lock').createSync();
    expect(await DesktopPreferences().getAll(), lost);
    expect(prefs.lengthSync(), 0);
    expect(logs.join(), contains('invalid_preferences'));
  });

  test(
    'lost settings cannot become a fresh install during publication',
    () async {
      prefs.writeAsStringSync('{');
      final stop = _StopFile(File('${prefs.path}.tmp'), _Stage.partial);
      DesktopStoreFile.fileForTesting = (path) =>
          path == stop.path && File('${prefs.path}.unreadable').existsSync()
          ? stop
          : File(path);
      addTearDown(() => DesktopStoreFile.fileForTesting = null);
      await expectLater(DesktopPreferences().getAll(), failure);
      expect(stop.reached, isTrue);
      expect(prefs.readAsStringSync(), '{');
      DesktopStoreFile.fileForTesting = null;
      expect(await DesktopPreferences().getAll(), lost);
    },
  );

  for (final code in [0, 5]) {
    test('DPAPI refusal $code never offers Start fresh', () async {
      secure.writeAsBytesSync([9]);
      protection.refusal = code;
      await expectLater(store.checkForRecovery(), failure);
      expect(logs.join(), contains('dpapi_refused'));
      expect(secure.readAsBytesSync(), [9]);
    });
  }

  for (final code in [13, 87, 0x80090005, 0x8009000B]) {
    test('DPAPI error $code offers recovery without moving the file', () async {
      secure.writeAsBytesSync([9]);
      protection.refusal = code;
      expect(await store.checkForRecovery(), isNotNull);
      expect(logs.join(), contains('dpapi_bad_data'));
      expect(secure.readAsBytesSync(), [9]);
    });
  }

  test('startup retries share the same lock deadline', () async {
    final owner = await OwnedFileLock.tryAcquire(File('${prefs.path}.lock'));
    addTearDown(owner!.close);
    final watch = Stopwatch()..start();
    final temp = File('${prefs.path}.tmp')..writeAsStringSync('owned');
    for (var i = 0; i < 2; i++) {
      await expectLater(DesktopPreferences().getAll(), failure);
    }
    expect(watch.elapsedMilliseconds, inInclusiveRange(1900, 3500));
    expect(temp.readAsStringSync(), 'owned');
    expect(logs.join(), contains('reason=busy'));
  });

  Future<void> erase(LocalDataIdentity owner) async {
    final container = ProviderContainer(
      overrides: [
        localDataPartitionHooksProvider.overrideWith(
          RiverpodLocalDataPartitionHooks.new,
        ),
      ],
    );
    addTearDown(container.dispose);
    final hooks = container.read(localDataPartitionHooksProvider);
    await hooks.eraseClosedAccountDatabase(owner);
  }

  test(
    'an undeletable settings archive never blocks a valid session',
    () async {
      final blocked = Directory('${prefs.path}.unreadable')..createSync();
      FlutterSecureStorage.setMockInitialValues({
        SecureSupabaseAuthStorage.sessionStorageKey: 'synthetic',
      });
      final auth = SecureSupabaseAuthStorage(legacySessionKey: 'session');
      await auth.initialize();
      await auth.persistSession('next');
      expect(await auth.accessToken(), 'next');
      expect(logs.join(), contains('operation=erase'));
      blocked.deleteSync();
      final archive = File(blocked.path)..createSync();
      await auth.persistSession('again');
      expect(archive.existsSync(), isFalse);
    },
  );

  test('archive refusal is reported only after erasing other data', () async {
    final account = LocalDataIdentity.authenticated('first');
    final db = await AppDatabase.getDatabaseFile(identity: account);
    await db.create(recursive: true);
    FlutterSecureStorage.setMockInitialValues({});
    Directory('${prefs.path}.unreadable').createSync();
    await eraseLocalDataAccountPreferences(account);
    await expectLater(erase(account), failure);
    expect(db.existsSync(), isFalse);
  });

  if (Platform.isLinux) {
    test('temporary and published settings are owner-only', () async {
      final settings = DesktopPreferences();
      final stop = _StopFile(File('${prefs.path}.tmp'), _Stage.partial);
      expect(await _withFile(stop, settings.clear), isFalse);
      expect(stop.modeAtFirstByte, 0x180);
      expect(await settings.clear(), isTrue);
      expect((await prefs.stat()).mode & 0x1ff, 0x180);
    });

    test('migration follows the settings link without replacing it', () async {
      final target = File('${prefs.path}.target')
        ..writeAsStringSync('{"flutter.session":"synthetic"}');
      final link = Link(prefs.path)..createSync(p.basename(target.path));
      FlutterSecureStorage.setMockInitialValues({});
      await SecureSupabaseAuthStorage(legacySessionKey: 'session').initialize();
      expect(link.existsSync(), isTrue);
      expect(jsonDecode(target.readAsStringSync()), isEmpty);
      target.writeAsStringSync('{');
      final settings = DesktopPreferences();
      expect(await settings.getAll(), lost);
      expect(await settings.clear(), isTrue);
      expect(link.existsSync(), isTrue);
      expect(target.readAsStringSync(), '{}');
    });
  }

  test('unavailable lock permits only reads of the committed files', () async {
    prefs.writeAsStringSync('{"flutter.setting":true}');
    await store.write(key: 'entry', value: 'old', options: _options);
    for (final file in [prefs, secure]) {
      final lock = File('${file.path}.lock');
      if (await lock.exists()) await lock.delete();
      Directory(lock.path).createSync();
    }
    final settings = DesktopPreferences();
    expect(await settings.getAll(), {'flutter.setting': true});
    expect(await settings.clear(), isFalse);
    expect(await store.checkForRecovery(), isNull);
    expect(await store.readAll(options: _options), {'entry': 'old'});
    await expectLater(store.deleteAll(options: _options), failure);
    expect(logs.join(), contains('lock_unavailable'));
  });

  test('a held temporary file allows preference edits and cleanup', () async {
    final settings = DesktopPreferences();
    prefs.writeAsStringSync('{"flutter.setting":true}');
    final held = Directory('${prefs.path}.tmp')..createSync();
    final archive = File('${prefs.path}.unreadable')..createSync();
    final unrelated = File('${held.path}.other')..createSync();
    final stale = File('${held.path}.2')..writeAsStringSync('stale');
    expect(await settings.getAll(), {'flutter.setting': true});
    expect(stale.existsSync(), isFalse);
    expect(
      logs.where((line) => line.contains('reason=temporary_busy')),
      hasLength(1),
    );
    expect(await settings.setValue('bool', 'flutter.next', true), isTrue);
    expect(await settings.remove('flutter.setting'), isTrue);
    await DesktopPreferences.eraseUnreadable(requiredForErasure: true);
    expect(archive.existsSync(), isFalse);
    expect(held.existsSync(), isTrue);
    held.deleteSync();
    final released = File(held.path)..createSync();
    expect(await settings.getAll(), {'flutter.next': true});
    expect(released.existsSync(), isFalse);
    expect(unrelated.existsSync(), isTrue);
  });

  test('a held temporary file allows Windows migration and edits', () async {
    final old = {'legacy': 'kept'};
    final windows = WindowsSecureStore(
      protection: protection,
      legacy: TestFlutterSecureStoragePlatform(old),
    );
    await windows.write(key: 'entry', value: 'old', options: _options);
    final held = Directory('${secure.path}.tmp')..createSync();
    expect(await windows.checkForRecovery(), isNull);
    expect(await windows.read(key: 'legacy', options: const {}), 'kept');
    expect(old, isEmpty);
    old['more'] = 'migrated';
    expect(await windows.readAll(options: const {}), {
      'entry': 'old',
      'legacy': 'kept',
      'more': 'migrated',
    });
    expect(old, isEmpty);
    await windows.write(key: 'entry', value: 'new', options: _options);
    await windows.delete(key: 'legacy', options: _options);
    expect(held.existsSync(), isTrue);
    held.deleteSync();
    final released = File(held.path)..createSync();
    final stale = File('${held.path}.1')..createSync();
    expect(await windows.readAll(options: _options), {
      'entry': 'new',
      'more': 'migrated',
    });
    expect(released.existsSync() || stale.existsSync(), isFalse);
  });

  test('missing keys need no publication, pending edits still do', () async {
    final settings = DesktopPreferences();
    expect(await settings.remove('flutter.missing'), isTrue);
    await store.delete(key: 'missing', options: _options);
    expect(prefs.existsSync() || secure.existsSync(), isFalse);
    final held = [
      for (var i = 0; i <= 8; i++)
        Directory('${prefs.path}.tmp${i == 0 ? '' : '.$i'}')..createSync(),
    ];
    expect(await settings.setValue('bool', 'flutter.next', true), isFalse);
    expect(await settings.remove('flutter.missing'), isFalse);
    expect(held.every((entry) => entry.existsSync()), isTrue);
    held.last.deleteSync();
    expect(await settings.remove('flutter.missing'), isTrue);
    expect(await settings.getAll(), {'flutter.next': true});
  });

  test('mixed Windows maps retain their readable entries', () async {
    secure.writeAsBytesSync(
      protection.protect(utf8.encode('{"entry":"kept","other":1}')),
    );
    expect(await store.checkForRecovery(), isNull);
    expect(await store.readAll(options: _options), {'entry': 'kept'});
  });

  void installWindowsStore() {
    final original = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = WindowsSecureStore(
      protection: protection,
      legacy: TestFlutterSecureStoragePlatform({}),
    );
    addTearDown(() => FlutterSecureStoragePlatform.instance = original);
  }

  test('protected archive refusal follows ordinary erasure', () async {
    installWindowsStore();
    final account = LocalDataIdentity.authenticated('first');
    final db = await AppDatabase.getDatabaseFile(identity: account);
    await db.create(recursive: true);
    final archive = File('${prefs.path}.unreadable')..createSync();
    Directory('${secure.path}.unreadable.2').createSync();
    await expectLater(erase(account), failure);
    expect(db.existsSync(), isFalse);
    expect(archive.existsSync(), isFalse);
    expect(logs.join(), contains('operation=erase'));
  });

  for (final erasing in [true, false]) {
    test(
      'retire damaged settings after ${erasing ? 'erasure' : 'migration'}',
      () async {
        final archive = File('${prefs.path}.unreadable')
          ..writeAsStringSync('{');
        final protected = File('${secure.path}.unreadable')..createSync();
        final other = File('${protected.path}.7')..createSync();
        final unrelated = File('${protected.path}.7.other')..createSync();
        if (erasing) {
          installWindowsStore();
          final owner = LocalDataIdentity.authenticated('first');
          await eraseLocalDataAccountPreferences(owner);
          await erase(owner);
        } else {
          prefs.writeAsStringSync('{"flutter.session":"synthetic"}');
          FlutterSecureStorage.setMockInitialValues({});
          await SecureSupabaseAuthStorage(
            legacySessionKey: 'session',
          ).initialize();
        }
        expect(archive.existsSync(), isFalse);
        expect(protected.existsSync(), !erasing);
        expect(other.existsSync(), !erasing);
        expect(unrelated.existsSync(), isTrue);
      },
    );
  }

  for (final stage in _Stage.values) {
    if (Platform.isWindows && stage.index >= _Stage.rename.index) continue;
    test('only whole files survive a stop at ${stage.name}', () async {
      const initial = '{"flutter.choice":"old","other":42}';
      prefs.writeAsStringSync(initial);
      final temp = File('${prefs.path}.tmp')..writeAsStringSync('stale');
      final stop = _StopFile(temp, stage);
      final settings = DesktopPreferences();
      expect(
        await _withFile(
          stop,
          () => settings.setValue('String', 'flutter.choice', 'new'),
        ),
        isFalse,
      );
      expect(stop.reached, isTrue);
      expect(temp.existsSync(), isFalse);
      final published = stage == _Stage.published;
      expect(jsonDecode(prefs.readAsStringSync()), {
        'flutter.choice': published ? 'new' : 'old',
        'other': 42,
      });
      await store.write(key: 'entry', value: 'old', options: _options);
      final cut = _StopFile(File('${secure.path}.tmp'), stage);
      await expectLater(
        _withFile(
          cut,
          () => store.write(key: 'entry', value: _sentinel, options: _options),
        ),
        failure,
      );
      expect(cut.reached, isTrue);
      expect(logs.join(), contains('storage.file_journal.degraded'));
      expect(logs.join(), isNot(contains(_sentinel)));
      expect(await store.readAll(options: _options), {
        'entry': published ? _sentinel : 'old',
      });
    });
  }

  test('failed edits precede newer saves and reads separate batches', () async {
    final settings = DesktopPreferences();
    Future<bool> save(String key, bool on) =>
        settings.setValue('bool', 'flutter.$key', on);
    final stop = _StopFile(File('${prefs.path}.tmp'), _Stage.partial);
    expect(
      await _withFile(
        stop,
        () => Future.wait([
          save('backup_encryption_enabled', true),
          save('schedule', false),
          save('later', false),
        ]),
      ),
      everyElement(isFalse),
    );
    final next = save('later', true);
    final read = settings.getAll();
    final last = save('later', false);
    expect(await next && await last, isTrue);
    expect(await read, {
      'flutter.backup_encryption_enabled': true,
      'flutter.schedule': false,
      'flutter.later': true,
    });
    expect((await settings.getAll())['flutter.later'], isFalse);
  });

  test('malformed protected JSON stays private until confirmed', () async {
    final bytes = protection.protect(utf8.encode('{"entry":"$_sentinel"'));
    secure.writeAsBytesSync(bytes);
    await expectLater(store.delete(key: 'entry', options: _options), failure);
    expect(secure.readAsBytesSync(), bytes);
    expect(logs.join(), contains('storage.secure_storage_read.failed'));
    expect(logs.join(), isNot(contains(_sentinel)));
    expect(await store.checkForRecovery(), isNotNull);
  });

  test('Start fresh rechecks damage and never moves a refused store', () async {
    await store.write(key: 'entry', value: _sentinel, options: _options);
    final original = secure.readAsBytesSync();
    protection.refusal = 13;
    final recovery = (await store.checkForRecovery())!;
    await expectLater(store.deleteAll(options: _options), failure);
    await expectLater(
      store.write(key: 'entry', value: 'new', options: _options),
      failure,
    );
    protection.refusal = 5;
    await expectLater(recovery(), failure);
    expect(secure.readAsBytesSync(), original);
    protection.refusal = null;
    expect(await recovery(), isFalse);
    secure.writeAsBytesSync([9]);
    protection.refusal = 0x80090005;
    expect(await recovery(), isFalse);
    final confirmed = (await store.checkForRecovery())!;
    expect(await confirmed(), isTrue);
    expect(File('${secure.path}.unreadable').readAsBytesSync(), [9]);
    expect(logs.join(), contains('dpapi_bad_data'));
    expect(logs.join(), isNot(contains(_sentinel)));
  });
}

// Invoked in separate workers by scripts/probe_desktop_storage.ps1.
Future<void> _probe(String stage) async {
  const root = String.fromEnvironment('PROBE_ROOT');
  expect(Platform.isWindows, isTrue);
  expect(p.equals(p.dirname(root), Directory.systemTemp.path), isTrue);
  expect(p.basename(root), matches(r'^desktop-probe-[a-f0-9]{32}$'));
  final secure = File(p.join(root, 'flutter_secure_storage.dat'));
  if (stage == 'half' || stage == 'short') {
    final intact = await secure.readAsBytes();
    final half = stage == 'half';
    final cut = Uint8List.sublistView(
      intact,
      0,
      half ? intact.length ~/ 2 : 16,
    );
    expect(
      () => const WindowsDataProtection().unprotect(cut),
      throwsA(
        isA<DesktopStoreFailure>()
            .having((e) => e.reason, 'reason', 'dpapi_bad_data')
            .having((e) => e.windowsError, 'windowsError', half ? 13 : 87),
      ),
    );
    return;
  }
  final paths = _Support(Directory(root));
  PathProviderPlatform.instance = paths;
  final old = SharedPreferencesWindows()..pathProvider = paths;
  final legacy = FlutterSecureStorageWindows();
  final settings = DesktopPreferences();
  final store = WindowsSecureStore();
  final prefs = File(p.join(root, 'shared_preferences.json'));
  Future<bool> set() => settings.setValue('String', 'flutter.choice', 'new');
  Future<void> write() =>
      store.write(key: 'entry', value: _sentinel, options: _options);
  if (stage != 'verify') {
    final plain = stage == 'preferences';
    if (plain) {
      expect(await old.setValue('String', 'flutter.choice', 'old'), isTrue);
    } else {
      await legacy.write(key: 'entry', value: 'old', options: _options);
    }
    final path = await (plain ? prefs : secure).resolveSymbolicLinks();
    final stop = _StopFile(
      File('$path.tmp'),
      _Stage.flush,
      killMarker: File(p.join(root, '$stage.ready')),
    );
    await _withFile(stop, () async {
      if (plain) {
        await set();
      } else {
        await write();
      }
    });
    fail('worker survived flush');
  }
  final temp = File('${prefs.path}.tmp');
  final blob = File('${secure.path}.tmp');
  expect(jsonDecode(await temp.readAsString()), {'flutter.choice': 'new'});
  final bytes = await blob.readAsBytes();
  expect(latin1.decode(bytes), isNot(contains(_sentinel)));
  expect(
    jsonDecode(utf8.decode(const WindowsDataProtection().unprotect(bytes))),
    {'entry': _sentinel},
  );
  expect(await settings.getAll(), {'flutter.choice': 'old'});
  expect(await store.readAll(options: _options), {'entry': 'old'});
  expect(temp.existsSync() || blob.existsSync(), isFalse);
  expect(await set(), isTrue);
  await write();
  expect(await old.getAll(), {'flutter.choice': 'new'});
  expect(await legacy.readAll(options: _options), {'entry': _sentinel});
  final intact = await secure.readAsBytes();
  final damaged = intact.toList();
  damaged[0] ^= 0xff;
  await secure.writeAsBytes(damaged, flush: true);
  await expectLater(write(), throwsA(isA<DesktopStoreFailure>()));
  expect(await secure.readAsBytes(), damaged);
  await secure.writeAsBytes(intact, flush: true);
  expect(await store.readAll(options: _options), {'entry': _sentinel});
}

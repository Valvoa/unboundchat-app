// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/storage/private_files/private_file_envelope.dart';
import 'package:unboundchat/services/storage/private_files/private_file_keys.dart';
import 'package:unboundchat/services/storage/private_files/private_file_manifest.dart';
import 'package:unboundchat/services/storage/private_files/private_file_native_io.dart';
import 'package:unboundchat/services/storage/private_files/private_file_operations.dart';
import 'package:unboundchat/services/storage/private_files/private_file_store_impl.dart';

const _guest = LocalDataIdentity.guest();
const _key = '1111111111111111111111111111111111111111111111111111111111111111';
const _uuid = '00000000-0000-4000-8000-000000000001';
const _otherUuid = '00000000-0000-4000-8000-000000000002';
final _bytes = utf8.encode('synthetic immutable snapshot λ𐐀');

class _Bootstrap extends SecureStorageService {
  String? value;
  Future<void> Function()? onWrite;
  @override
  Future<String?> readPrivateFileBootstrap() async => value;
  @override
  Future<void> writePrivateFileBootstrap(String text) async {
    value = text;
    final hook = onWrite;
    onWrite = null;
    await hook?.call();
  }

  @override
  Future<void> deletePrivateFileBootstrap() async {
    value = null;
  }
}

class _ReadCalls extends PrivateFileNativeCalls {
  _ReadCalls(
    super.handle, {
    this.closeGate,
    this.replayGate,
    this.mutateOnRewind,
    this.unknownClose = false,
  });
  final (Completer<void>, Completer<void>)? closeGate;
  final (Completer<void>, Completer<void>)? replayGate;
  final Future<void> Function()? mutateOnRewind;
  final bool unknownClose;
  bool replay = false;
  bool held = false;
  int closes = 0;
  @override
  Future<void> seek(int offset) async {
    await super.seek(offset);
    replay = true;
    await mutateOnRewind?.call();
  }

  @override
  Future<Uint8List> read(int count) async {
    final result = await super.read(count);
    if (replay && !held && replayGate != null) {
      held = true;
      replayGate!.$1.complete();
      await replayGate!.$2.future;
    }
    return result;
  }

  @override
  Future<void> close() async {
    closes++;
    await super.close();
    if (closeGate != null) {
      closeGate!.$1.complete();
      await closeGate!.$2.future;
    }
    if (unknownClose) {
      throw const FileSystemException('Synthetic native close receipt lost');
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late AppDatabase db;
  late _Bootstrap bootstrap;
  late LocalDataWorkAdmissionBarrier admission;
  late LocalDataExportOperationBarrier exports;
  late PrivateFileOperationOwner owner;
  late PrivateFileManifest manifest;
  late ManifestPrivateFileStore store;
  var retainedDebt = false;

  ManifestPrivateFileStore reader({
    PrivateFileNativeIo? native,
    PrivateFileRootKeyReader? key,
  }) => ManifestPrivateFileStore(
    root: root,
    manifest: manifest,
    envelope: PrivateFileEnvelope(
      keys: PrivateFileKeys(readRoot: key ?? (_) async => _key),
    ),
    nativeIo: native,
  );
  PrivateWorkspaceReadSelection selection({
    PrivateWorkspaceScope scope = PrivateWorkspaceScope.home,
    String? uuid,
    int? current,
    int? history,
  }) => PrivateWorkspaceReadSelection(
    scope: scope,
    scopeId: scope == PrivateWorkspaceScope.home ? null : 1,
    path: 'synthetic.txt',
    expectedFileUuid: uuid,
    expectedCurrentRevision: current,
    historicalRevision: history,
  );
  PrivateFileBinding binding(String object, List<int> bytes) =>
      PrivateFileBinding(
        owner: _guest,
        objectId: object,
        revision: 1,
        logicalLength: bytes.length,
      );
  Future<PrivateWorkspacePublicationReceipt> publish({
    PrivateWorkspaceScope scope = PrivateWorkspaceScope.home,
    String object = 'first',
    List<int>? bytes,
    String mime = 'text/plain',
  }) async {
    final data = bytes ?? _bytes;
    final expected = await store.captureWorkspacePublication(
      PrivateWorkspaceWrite(
        scope: scope,
        scopeId: scope == PrivateWorkspaceScope.home ? null : 1,
        fileUuid: _uuid,
        path: 'synthetic.txt',
        mimeType: mime,
        kind: PrivateWorkspaceKind.document,
        actor: PrivateWorkspaceActor.user,
      ),
    );
    final prepared = await store.prepareWorkspacePublication(
      binding(object, data),
      Stream.value(data),
      expectation: expected,
    );
    return prepared.publish();
  }

  Future<int> nonClosedLeases() async =>
      (await db
              .customSelect(
                "SELECT COUNT(*) n FROM private_file_leases WHERE state!='closed'",
              )
              .getSingle())
          .read<int>('n');
  Future<void> settled() async {
    expect(await nonClosedLeases(), 0);
    expect(bootstrap.value, isNull);
    expect(owner.hasRetainedNativeHandles, isFalse);
  }

  Future<void> corrupt(String object) async {
    final file = File('${root.path}/guest.$object.1.ucpf');
    final bytes = await file.readAsBytes();
    bytes[bytes.length - 1] ^= 1;
    await file.writeAsBytes(bytes, flush: true);
  }

  PrivateFileNativeIo observedNative(void Function() opened) =>
      PrivateFileNativeIo(
        open: (file, mode) async {
          opened();
          return PrivateFileNativeCalls(await file.open(mode: mode));
        },
      );

  setUp(() async {
    retainedDebt = false;
    root = await Directory.systemTemp.createTemp('private-workspace-snapshot-');
    db = AppDatabase.forTesting(
      NativeDatabase(File('${root.path}/manifest.sqlite')),
    );
    bootstrap = _Bootstrap();
    admission = LocalDataWorkAdmissionBarrier(_guest);
    exports = LocalDataExportOperationBarrier();
    owner = await PrivateFileOperationOwner.acquire(
      identity: _guest,
      admission: admission,
      exports: exports,
      lockDirectory: root,
    );
    manifest = PrivateFileManifest(
      database: db,
      bootstrap: bootstrap,
      owner: owner,
    );
    store = reader();
    await db.customStatement(
      "INSERT INTO projects(id,name) VALUES(1,'Synthetic')",
    );
    await db.customStatement(
      "INSERT INTO conversations(id,title) VALUES(1,'Synthetic')",
    );
  });
  tearDown(() async {
    if (!retainedDebt) {
      await owner.close();
    }
    await db.close();
    if (!retainedDebt) {
      await root.delete(recursive: true);
    }
    // The uncertain-close fixture retains its real OS owner/root until the
    // runner joins this test process. No fake retry advertises debt release.
  });

  test(
    'opaque reader binds original database and actual bootstrap objects',
    () async {
      await publish();
      final bound = store.bindWorkspaceReader(
        database: db,
        secureStorage: bootstrap,
      );
      final value = await bound.readSnapshot(selection(), database: db);
      expect(value.bytes, _bytes);
      await settled();
    },
  );

  test('same-identity foreign database cannot mint opaque reader', () async {
    final foreign = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(foreign.close);
    expect(
      () => store.bindWorkspaceReader(
        database: foreign,
        secureStorage: bootstrap,
      ),
      throwsA(isA<PrivateFileException>()),
    );
    expect(await nonClosedLeases(), 0);
  });

  test('same-identity foreign bootstrap cannot mint opaque reader', () async {
    expect(
      () =>
          store.bindWorkspaceReader(database: db, secureStorage: _Bootstrap()),
      throwsA(isA<PrivateFileException>()),
    );
    expect(await nonClosedLeases(), 0);
  });

  test(
    'each opaque read refuses foreign database before actual native open',
    () async {
      await publish();
      var opens = 0;
      final actual = reader(native: observedNative(() => opens++));
      final bound = actual.bindWorkspaceReader(
        database: db,
        secureStorage: bootstrap,
      );
      final foreign = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(foreign.close);
      await expectLater(
        bound.readSnapshot(selection(), database: foreign),
        throwsA(isA<PrivateFileException>()),
      );
      expect(opens, 0);
      await settled();
    },
  );

  test(
    'retired generation cannot mint or reuse opaque reader after A-B-A',
    () async {
      await publish();
      final bound = store.bindWorkspaceReader(
        database: db,
        secureStorage: bootstrap,
      );
      await admission.closeAndWait();
      expect(
        () => store.bindWorkspaceReader(database: db, secureStorage: bootstrap),
        throwsA(isA<PrivateFileException>()),
      );
      admission.open(LocalDataIdentity.authenticated('synthetic-foreign'));
      await admission.closeAndWait();
      admission.open(_guest);
      await expectLater(
        bound.readSnapshot(selection(), database: db),
        throwsA(isA<PrivateFileException>()),
      );
      await settled();
    },
  );

  test(
    'opaque reader retains admission through held key and actual cleanup',
    () async {
      await publish();
      final entered = Completer<void>();
      final release = Completer<String?>();
      final actual = reader(
        key: (_) {
          if (!entered.isCompleted) {
            entered.complete();
          }
          return release.future;
        },
      );
      final bound = actual.bindWorkspaceReader(
        database: db,
        secureStorage: bootstrap,
      );
      final observed = expectLater(
        bound.readSnapshot(selection(), database: db),
        throwsA(isA<PrivateFileException>()),
      );
      await entered.future;
      var closed = false;
      final closing = admission.closeAndWait().then((_) => closed = true);
      try {
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        release.complete(_key);
        await observed;
        await closing;
        await settled();
      } finally {
        if (!release.isCompleted) {
          release.complete(_key);
        }
        await observed;
        await closing;
      }
    },
  );

  test('opaque reader optional guard only denies read authority', () async {
    await publish();
    var opens = 0;
    final bound = reader(
      native: observedNative(() => opens++),
    ).bindWorkspaceReader(database: db, secureStorage: bootstrap);
    await expectLater(
      bound.readSnapshot(
        selection(),
        database: db,
        checkCurrent: () => throw StateError('Synthetic retired consumer'),
      ),
      throwsStateError,
    );
    expect(opens, 0);
    await settled();
  });

  for (final scope in PrivateWorkspaceScope.values) {
    test(
      'scoped ${scope.name} snapshot binds metadata and actual authenticated bytes',
      () async {
        await publish(scope: scope);
        final result = await store.readWorkspaceSnapshot(
          selection(scope: scope, uuid: _uuid, current: 1),
        );
        expect(result.bytes, _bytes);
        expect(result.metadata.fileUuid, _uuid);
        expect(result.metadata.scope, scope);
        expect(
          result.metadata.scopeId,
          scope == PrivateWorkspaceScope.home ? null : 1,
        );
        expect(result.metadata.path, 'synthetic.txt');
        expect(result.metadata.revision, 1);
        expect(result.metadata.currentRevision, 1);
        expect(
          result.metadata.contentHash,
          crypto.sha256.convert(_bytes).toString(),
        );
        expect(result.metadata.sizeBytes, _bytes.length);
        await settled();
      },
    );
  }

  test(
    'explicit immutable history uses selected MIME size hash and revision',
    () async {
      await publish(mime: 'text/plain');
      final second = utf8.encode('synthetic newer longer revision');
      await publish(object: 'second', bytes: second, mime: 'text/markdown');
      final result = await store.readWorkspaceSnapshot(
        selection(uuid: _uuid, current: 2, history: 1),
      );
      expect(result.bytes, _bytes);
      expect(result.metadata.mimeType, 'text/plain');
      expect(result.metadata.revision, 1);
      expect(result.metadata.currentRevision, 2);
      expect(result.metadata.sizeBytes, _bytes.length);
      expect(
        result.metadata.contentHash,
        crypto.sha256.convert(_bytes).toString(),
      );
      await settled();
    },
  );

  test(
    'immutable byte result refuses list buffer and ByteData mutation',
    () async {
      await publish();
      final result = await store.readWorkspaceSnapshot(selection());
      expect(() => result.bytes[0] = 0, throwsUnsupportedError);
      expect(
        () => result.bytes.buffer.asUint8List()[0] = 0,
        throwsUnsupportedError,
      );
      expect(
        () => result.bytes.buffer.asByteData().setUint8(0, 0),
        throwsUnsupportedError,
      );
      final producer = Uint8List.fromList(_bytes);
      final isolated = PrivateWorkspaceByteSnapshot(result.metadata, producer);
      producer[0] = 0;
      expect(isolated.bytes, _bytes);
      expect(result.bytes, _bytes);
      await settled();
    },
  );

  final mutations = <String, String>{
    'UUID': "UPDATE workspace_files SET file_uuid='$_otherUuid'",
    'scope': "UPDATE workspace_files SET scope='project',project_id=1",
    'path': "UPDATE workspace_files SET path='renamed.txt'",
    'revision': 'UPDATE workspace_files SET current_revision=2',
    'size': 'UPDATE workspace_files SET size_bytes=size_bytes+1',
    'hash': "UPDATE workspace_files SET content_hash='${'2' * 64}'",
    'MIME': "UPDATE workspace_files SET mime_type='text/markdown'",
    'deleted': 'UPDATE workspace_files SET is_deleted=1',
    'reference version':
        "UPDATE private_file_references SET reference_version=reference_version+1 WHERE owner_kind='workspaceHead'",
    'object proof':
        "UPDATE private_file_objects SET ciphertext_sha256='${'2' * 64}'",
  };
  for (final mutation in mutations.entries) {
    test(
      'actual ${mutation.key} change before consumer TX refuses captured source',
      () async {
        await publish();
        bootstrap.onWrite = () => db.customStatement(mutation.value);
        var opens = 0;
        await expectLater(
          reader(
            native: observedNative(() => opens++),
          ).readWorkspaceSnapshot(selection()),
          throwsA(isA<PrivateFileException>()),
        );
        expect(opens, 0);
        expect(await File('${root.path}/guest.first.1.ucpf').exists(), isTrue);
        await settled();
      },
    );
  }

  test(
    'head rewritten after actual lease admission cannot replace snapshot bytes',
    () async {
      await publish();
      final futureBytes = utf8.encode('synthetic future bytes');
      final proof = await store.put(
        binding('future', futureBytes),
        Stream.value(futureBytes),
      );
      final entered = Completer<void>();
      final release = Completer<String?>();
      final work = reader(
        key: (_) {
          if (!entered.isCompleted) {
            entered.complete();
          }
          return release.future;
        },
      ).readWorkspaceSnapshot(selection(uuid: _uuid, current: 1));
      final observed = expectLater(
        work,
        completion(isA<PrivateWorkspaceByteSnapshot>()),
      );
      await entered.future;
      try {
        expect(await nonClosedLeases(), 1);
        await db.transaction(() async {
          await db.customStatement(
            'UPDATE workspace_files SET current_revision=2,local_revision=1,size_bytes=?,content_hash=?,mime_type=?',
            [futureBytes.length, proof.logicalSha256, 'text/markdown'],
          );
          await db.customStatement(
            "UPDATE private_file_references SET object_id='future',reference_version=reference_version+1 WHERE owner_kind='workspaceHead'",
          );
        });
        release.complete(_key);
        final result = await work;
        await observed;
        expect(result.bytes, _bytes);
        expect(result.metadata.currentRevision, 1);
        expect(result.metadata.mimeType, 'text/plain');
        await expectLater(
          store.readWorkspaceSnapshot(selection(uuid: _uuid, current: 1)),
          throwsA(isA<PrivateFileException>()),
        );
        await settled();
      } finally {
        if (!release.isCompleted) {
          release.complete(_key);
        }
        await observed;
      }
    },
  );

  for (final expectation in [
    'UUID',
    'current revision',
    'historical revision',
    'foreign scope',
  ]) {
    test(
      'exact $expectation selection cannot adopt another file lifetime',
      () async {
        await publish();
        final wanted = switch (expectation) {
          'UUID' => selection(uuid: _otherUuid),
          'current revision' => selection(current: 2),
          'historical revision' => selection(history: 2),
          _ => selection(scope: PrivateWorkspaceScope.project),
        };
        await expectLater(
          store.readWorkspaceSnapshot(wanted),
          throwsA(isA<PrivateFileException>()),
        );
        await settled();
      },
    );
  }

  for (final locator in [
    'private-file:v2:future',
    'PRIVATE-FILE:v1:first',
    ' private-file:v1:first',
    'private-file:v1:../escape',
    'legacy/source',
    '',
  ]) {
    test(
      'selected locator ${jsonEncode(locator)} refuses without native fallback',
      () async {
        await publish();
        await db.customStatement('UPDATE workspace_files SET storage_path=?', [
          locator,
        ]);
        var opens = 0;
        await expectLater(
          reader(
            native: observedNative(() => opens++),
          ).readWorkspaceSnapshot(selection()),
          throwsA(isA<PrivateFileException>()),
        );
        expect(opens, 0);
        await settled();
      },
    );
  }

  for (final tuple in ['format', 'key', 'state']) {
    test(
      'unknown object $tuple refuses before opening selected source',
      () async {
        await publish();
        await db.customStatement(switch (tuple) {
          'format' => 'UPDATE private_file_objects SET format_version=2',
          'key' => 'UPDATE private_file_objects SET key_id=2',
          _ => "UPDATE private_file_objects SET state='deletePending'",
        });
        var opens = 0;
        await expectLater(
          reader(
            native: observedNative(() => opens++),
          ).readWorkspaceSnapshot(selection()),
          throwsA(isA<PrivateFileException>()),
        );
        expect(opens, 0);
        await settled();
      },
    );
  }

  for (final replay in [false, true]) {
    test(
      'valid cache cannot bypass ${replay ? 'terminal replay' : 'initial'} authentication',
      () async {
        await publish();
        await db.customStatement(
          'UPDATE workspace_files SET extracted_text=?',
          [utf8.decode(_bytes)],
        );
        ManifestPrivateFileStore selected = store;
        if (replay) {
          selected = reader(
            native: PrivateFileNativeIo(
              open: (file, mode) async => _ReadCalls(
                await file.open(mode: mode),
                mutateOnRewind: () => corrupt('first'),
              ),
            ),
          );
        } else {
          await corrupt('first');
        }
        await expectLater(
          selected.readWorkspaceSnapshot(selection()),
          throwsA(isA<PrivateFileException>()),
        );
        await settled();
      },
    );
  }

  test(
    'plaintext cache is not hydrated by authenticated byte selection',
    () async {
      await publish();
      await db.customStatement('UPDATE workspace_files SET extracted_text=?', [
        'x' * (26 * 1024 * 1024),
      ]);
      final result = await store.readWorkspaceSnapshot(selection());
      expect(result.bytes, _bytes);
      await settled();
    },
  );

  test(
    'actual native close holds ordinary result until descriptor and SQL retirement',
    () async {
      await publish();
      final entered = Completer<void>();
      final release = Completer<void>();
      late _ReadCalls calls;
      final selected = reader(
        native: PrivateFileNativeIo(
          open: (file, mode) async => calls = _ReadCalls(
            await file.open(mode: mode),
            closeGate: (entered, release),
          ),
        ),
      );
      var completed = false;
      final work = selected.readWorkspaceSnapshot(selection()).then((result) {
        completed = true;
        return result;
      });
      final observed = expectLater(
        work,
        completion(isA<PrivateWorkspaceByteSnapshot>()),
      );
      await entered.future;
      try {
        expect(completed, isFalse);
        expect(await nonClosedLeases(), 1);
        expect(bootstrap.value, isNotNull);
        expect(owner.hasRetainedNativeHandles, isTrue);
        release.complete();
        expect((await work).bytes, _bytes);
        await observed;
        expect(calls.closes, 1);
        await settled();
      } finally {
        if (!release.isCompleted) {
          release.complete();
        }
        await observed;
      }
    },
  );

  test(
    'unknown native close refuses byte success and retains actual owner debt',
    () async {
      await publish();
      retainedDebt = true;
      final selected = reader(
        native: PrivateFileNativeIo(
          open: (file, mode) async =>
              _ReadCalls(await file.open(mode: mode), unknownClose: true),
        ),
      );
      await expectLater(
        selected.readWorkspaceSnapshot(selection()),
        throwsA(isA<PrivateFileNativeSettlementUnknown>()),
      );
      expect(bootstrap.value, isNotNull);
      expect(await nonClosedLeases(), 1);
      await expectLater(
        owner.close(),
        throwsA(isA<PrivateFileNativeSettlementUnknown>()),
      );
    },
  );

  test(
    'retired caller during held key read cannot receive plaintext',
    () async {
      await publish();
      final entered = Completer<void>();
      final release = Completer<String?>();
      var current = true;
      final work =
          reader(
            key: (_) {
              if (!entered.isCompleted) {
                entered.complete();
              }
              return release.future;
            },
          ).readWorkspaceSnapshot(
            selection(),
            checkCurrent: () {
              if (!current) {
                throw const PrivateFileException(
                  AppErrorCode.privateFileOwnerUnavailable,
                );
              }
            },
          );
      final observed = expectLater(work, throwsA(isA<PrivateFileException>()));
      await entered.future;
      try {
        current = false;
        release.complete(_key);
        await observed;
        await settled();
      } finally {
        if (!release.isCompleted) {
          release.complete(_key);
        }
        await observed;
      }
    },
  );

  test(
    'owner close joins held replay and delivers cancellation instead of bytes',
    () async {
      await publish();
      final entered = Completer<void>();
      final release = Completer<void>();
      final work = reader(
        native: PrivateFileNativeIo(
          open: (file, mode) async => _ReadCalls(
            await file.open(mode: mode),
            replayGate: (entered, release),
          ),
        ),
      ).readWorkspaceSnapshot(selection());
      final observed = expectLater(work, throwsA(isA<PrivateFileException>()));
      await entered.future;
      var closed = false;
      final closing = owner.close().then((_) => closed = true);
      try {
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        expect(await nonClosedLeases(), 1);
        release.complete();
        await observed;
        await closing;
        await exports.waitForIdle();
        expect(closed, isTrue);
        expect(bootstrap.value, isNull);
      } finally {
        if (!release.isCompleted) {
          release.complete();
        }
        await observed;
        await closing;
      }
    },
  );

  test(
    'held key generation close and A-to-B-to-A reopen cannot reuse snapshot authority',
    () async {
      await publish();
      final entered = Completer<void>();
      final release = Completer<String?>();
      final selected = reader(
        key: (_) {
          if (!entered.isCompleted) {
            entered.complete();
          }
          return release.future;
        },
      );
      final observed = expectLater(
        selected.readWorkspaceSnapshot(selection()),
        throwsA(isA<PrivateFileException>()),
      );
      await entered.future;
      var closed = false;
      final closing = admission.closeAndWait().then((_) => closed = true);
      try {
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        release.complete(_key);
        await observed;
        await closing;
        admission.open(LocalDataIdentity.authenticated('synthetic-other'));
        await admission.closeAndWait();
        admission.open(_guest);
        await expectLater(
          selected.readWorkspaceSnapshot(selection()),
          throwsA(isA<PrivateFileException>()),
        );
        expect(await nonClosedLeases(), 0);
        expect(bootstrap.value, isNull);
      } finally {
        if (!release.isCompleted) {
          release.complete(_key);
        }
        await observed;
        await closing;
      }
    },
  );

  test(
    'eight actual admitted consumers keep original capacity and reject ninth',
    () async {
      await publish();
      final entered = Completer<void>();
      final release = Completer<String?>();
      var keyReads = 0;
      final selected = reader(
        key: (_) {
          keyReads++;
          if (keyReads == 8) {
            entered.complete();
          }
          return release.future;
        },
      );
      final work = Future.wait(
        List.generate(8, (_) => selected.readWorkspaceSnapshot(selection())),
      );
      final observed = expectLater(work, completion(hasLength(8)));
      await entered.future;
      try {
        expect(await nonClosedLeases(), 8);
        await expectLater(
          selected.readWorkspaceSnapshot(selection()),
          throwsA(isA<PrivateFileException>()),
        );
        expect(await nonClosedLeases(), 8);
        release.complete(_key);
        final result = await work;
        await observed;
        expect(
          result.every(
            (value) =>
                crypto.sha256.convert(value.bytes).toString() ==
                value.metadata.contentHash,
          ),
          isTrue,
        );
        await settled();
      } finally {
        if (!release.isCompleted) {
          release.complete(_key);
        }
        await observed;
      }
    },
  );

  test(
    'opaque capture from another actual manifest cannot grant a lease',
    () async {
      await publish();
      final captured = await manifest.captureWorkspaceRead(selection(), null);
      final foreign = PrivateFileManifest(
        database: db,
        bootstrap: bootstrap,
        owner: owner,
      );
      await expectLater(
        foreign.beginWorkspaceRead(captured, 'foreign_capture', null),
        throwsA(isA<PrivateFileException>()),
      );
      await settled();
    },
  );

  test(
    'snapshot read preserves all existing metadata sync and writer flags',
    () async {
      await publish();
      await db.customStatement(
        "UPDATE workspace_files SET pending_sync=0,sync_disposition='acknowledged',metadata='synthetic',extracted_text='stale cache'",
      );
      final before =
          (await db.customSelect('SELECT * FROM workspace_files').getSingle())
              .data;
      final result = await store.readWorkspaceSnapshot(selection());
      expect(result.bytes, _bytes);
      final after =
          (await db.customSelect('SELECT * FROM workspace_files').getSingle())
              .data;
      expect(after, before);
      await settled();
    },
  );

  for (final bound in [-1, 0, 25 * 1024 * 1024 + 1]) {
    test(
      'explicit maximum $bound cannot weaken bounded snapshot admission',
      () async {
        await publish();
        var opens = 0;
        await expectLater(
          reader(
            native: observedNative(() => opens++),
          ).readWorkspaceSnapshot(selection(), maximumBytes: bound),
          throwsA(isA<PrivateFileException>()),
        );
        expect(opens, 0);
        await settled();
      },
    );
  }

  test(
    'authenticated empty snapshot supports explicit zero-byte maximum',
    () async {
      await publish(bytes: []);
      final result = await store.readWorkspaceSnapshot(
        selection(),
        maximumBytes: 0,
      );
      expect(result.bytes, isEmpty);
      expect(result.metadata.sizeBytes, 0);
      await settled();
    },
  );

  test(
    'selected missing row and missing key never invent bytes or a new key',
    () async {
      await publish();
      await expectLater(
        reader(key: (_) async => null).readWorkspaceSnapshot(selection()),
        throwsA(isA<PrivateFileException>()),
      );
      await settled();
      await db.customStatement('DELETE FROM workspace_files');
      var opens = 0;
      await expectLater(
        reader(
          native: observedNative(() => opens++),
        ).readWorkspaceSnapshot(selection()),
        throwsA(isA<PrivateFileException>()),
      );
      expect(opens, 0);
      await settled();
    },
  );

  test(
    'selector rejects invalid UUID path scope and revision before any SQL',
    () {
      expect(
        () => selection(uuid: 'foreign'),
        throwsA(isA<PrivateFileException>()),
      );
      expect(() => selection(current: 0), throwsA(isA<PrivateFileException>()));
      expect(() => selection(history: 0), throwsA(isA<PrivateFileException>()));
      expect(
        () => PrivateWorkspaceReadSelection(
          scope: PrivateWorkspaceScope.home,
          scopeId: 1,
          path: 'x',
        ),
        throwsA(isA<PrivateFileException>()),
      );
      for (final path in [
        '../escape',
        'private-file:v1:x/..',
        'dir//x',
        'x\n',
        'λ' * 128,
      ]) {
        expect(
          () => PrivateWorkspaceReadSelection(
            scope: PrivateWorkspaceScope.home,
            path: path,
          ),
          throwsA(isA<PrivateFileException>()),
        );
      }
    },
  );
}

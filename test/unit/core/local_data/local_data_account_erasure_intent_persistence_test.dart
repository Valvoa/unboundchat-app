// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';

const _channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
const _recordKey = 'unboundchat.pending_local_account_erasure_user_id_v1';

class _IntentStorage {
  final records = <String, String>{};
  int writes = 0;
  int deletes = 0;

  Future<Object?> handle(MethodCall call) async {
    final key = call.arguments['key'] as String;
    expect(key, _recordKey);
    switch (call.method) {
      case 'read':
        return read(key);
      case 'write':
        writes++;
        await write(key, call.arguments['value'] as String);
        return null;
      case 'delete':
        deletes++;
        records.remove(key);
        return null;
      default:
        throw StateError('Unexpected storage operation');
    }
  }

  Future<String?> read(String key) async => records[key];

  Future<void> write(String key, String value) async {
    records[key] = value;
  }
}

class _CommitThenThrowStorage extends _IntentStorage {
  final attemptedRecords = <String>[];

  @override
  Future<void> write(String key, String value) async {
    attemptedRecords.add(value);
    await super.write(key, value);
    if (attemptedRecords.length == 1) {
      throw PlatformException(code: 'storage_unavailable');
    }
  }
}

class _DelayedRepliesStorage extends _IntentStorage {
  final writeEntered = Completer<void>();
  final bReadEntered = Completer<void>();
  final commitWrite = Completer<void>();
  final writeCommitted = Completer<void>();
  final bSnapshotCaptured = Completer<void>();
  final replyToWrite = Completer<void>();
  final aVerificationEntered = Completer<void>();
  final replyToB = Completer<void>();
  final replyToA = Completer<void>();
  int _reads = 0;

  @override
  Future<void> write(String key, String value) async {
    writeEntered.complete();
    await commitWrite.future;
    await super.write(key, value);
    writeCommitted.complete();
    await replyToWrite.future;
  }

  @override
  Future<String?> read(String key) async {
    switch (++_reads) {
      case 2:
        bReadEntered.complete();
        await writeCommitted.future;
        final snapshot = await super.read(key);
        bSnapshotCaptured.complete();
        await replyToB.future;
        return snapshot;
      case 3:
        final snapshot = await super.read(key);
        aVerificationEntered.complete();
        await replyToA.future;
        return snapshot;
      default:
        return super.read(key);
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final account = LocalDataIdentity.authenticated('test-owner');
  final foreignAccount = LocalDataIdentity.authenticated('test-other');
  late SecureStorageLocalDataAccountErasureIntentPersistence store;
  late _IntentStorage storage;

  setUp(() {
    storage = _IntentStorage();
    messenger.setMockMethodCallHandler(_channel, storage.handle);
    store = SecureStorageLocalDataAccountErasureIntentPersistence(
      retryTransientFailures: false,
    );
  });

  // The pending-clear, in-flight-create and storage-operation state is
  // process-wide, so a test that leaves any of it behind fails here first.
  // The probe only detects the leak: it cannot reset that state, so later
  // tests in this file can still refuse or hang.
  tearDown(() async {
    messenger.setMockMethodCallHandler(_channel, _IntentStorage().handle);
    try {
      final probe = await store
          .create(account, requireCurrent: () {})
          .timeout(const Duration(seconds: 5));
      await store.clear(probe).timeout(const Duration(seconds: 5));
    } finally {
      messenger.setMockMethodCallHandler(_channel, null);
    }
  });

  test('starting for another account preserves the pending record', () async {
    final original = await store.create(account);

    await expectLater(store.create(foreignAccount), throwsStateError);

    expect(storage.writes, 1);
    expect(await store.read(), original);
  });

  test(
    'clearing with an identity or capability mismatch preserves the record',
    () async {
      final original = await store.create(account);
      final wrongCapability = base64Decode(original.capability);
      wrongCapability[0] ^= 1;
      final refusals = [
        LocalDataAccountErasureIntent(
          identity: foreignAccount,
          capability: original.capability,
        ),
        LocalDataAccountErasureIntent(
          identity: account,
          capability: base64Encode(wrongCapability),
        ),
      ];

      for (final intent in refusals) {
        await expectLater(store.clear(intent), throwsStateError);
        expect(storage.deletes, 0);
        expect(await store.read(), original);
      }
    },
  );

  test(
    'a Windows write retry resubmits the same intent after lost reply',
    () async {
      final backend = _CommitThenThrowStorage();
      messenger.setMockMethodCallHandler(_channel, backend.handle);
      final windowsStore =
          SecureStorageLocalDataAccountErasureIntentPersistence(
            retryTransientFailures: true,
            retryDelay: (_) => Duration.zero,
          );

      final intent = await windowsStore.create(account);

      expect(backend.writes, 2);
      expect(backend.attemptedRecords, [
        backend.attemptedRecords.first,
        backend.attemptedRecords.first,
      ]);
      expect(await windowsStore.read(), intent);
    },
  );

  test(
    'a second start can reuse the committed record before the first returns',
    () async {
      final delayed = _DelayedRepliesStorage();
      messenger.setMockMethodCallHandler(_channel, delayed.handle);
      var aCompleted = false;

      final a = store.create(account).whenComplete(() => aCompleted = true);
      await delayed.writeEntered.future;

      final b = store.create(account);
      await delayed.bReadEntered.future;
      delayed.commitWrite.complete();
      await delayed.bSnapshotCaptured.future;
      delayed.replyToWrite.complete();
      final enteredVerification = await Future.any([
        delayed.aVerificationEntered.future.then((_) => true),
        a.then((_) => false),
      ]);
      expect(
        enteredVerification,
        isTrue,
        reason: 'Start A returned before entering verification.',
      );

      delayed.replyToB.complete();
      final bResult = await b;
      expect(aCompleted, isFalse);

      delayed.replyToA.complete();
      expect(await a, bResult);
      expect(delayed.writes, 1);
      expect(delayed.records, hasLength(1));
      expect(await store.read(), bResult);
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );

  test(
    'a clear for an earlier intent never deletes a start it overlapped',
    () async {
      final delayed = _DelayedRepliesStorage();
      messenger.setMockMethodCallHandler(_channel, delayed.handle);
      final earlier = LocalDataAccountErasureIntent(
        identity: account,
        capability: base64Encode(List<int>.filled(32, 7)),
      );

      // The start selects an empty slot, then its write is held.
      final start = store.create(foreignAccount);
      await delayed.writeEntered.future;
      delayed.records[_recordKey] = jsonEncode({
        'version': 1,
        'user_id': account.userId,
        'capability': earlier.capability,
      });
      // An unrelated read takes the reply that waits for the commit.
      final unrelatedRead = store.read();
      await delayed.bReadEntered.future;
      final cleared = store
          .clear(earlier)
          .then<Object?>((_) => null, onError: (Object error) => error);
      // Unserialized, the clear matches the earlier intent here.
      await pumpEventQueue();
      delayed.commitWrite.complete();
      await delayed.bSnapshotCaptured.future;
      delayed.replyToWrite.complete();
      await pumpEventQueue();
      delayed.replyToA.complete();
      delayed.replyToB.complete();

      final started = await start;
      await unrelatedRead;
      final clearOutcome = await cleared;
      expect(
        await store.read(),
        started,
        reason: 'A clear for an earlier intent deleted the overlapping start.',
      );
      expect(clearOutcome, isA<StateError>());
      expect(delayed.deletes, 0);
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );

  test(
    'a live start refuses a pending clear instead of waiting for it',
    () async {
      final original = await store.create(account);
      final delayed = _DelayedRepliesStorage()..records.addAll(storage.records);
      messenger.setMockMethodCallHandler(_channel, delayed.handle);

      // The clear deletes, then its verification read is held.
      final cleared = store.clear(original);
      await delayed.bReadEntered.future;
      // The clear's held read is a storage operation too, so the storage-busy
      // rule also refuses this live start: removing only the pending-clear
      // refusal keeps this test green. It pins refusing over waiting; the test
      // 'a start never reuses an intent that a pending clear deletes' pins the
      // pending-clear refusal itself.
      await expectLater(
        store
            .create(foreignAccount, requireCurrent: () {})
            .timeout(const Duration(seconds: 5)),
        throwsA(isA<AccountErasureIntentPreWriteReadFailed>()),
      );
      expect(delayed.writes, 0);

      delayed.writeCommitted.complete();
      delayed.replyToB.complete();
      await cleared;
      expect(delayed.records, isEmpty);

      storage.records.clear();
      messenger.setMockMethodCallHandler(_channel, storage.handle);
      final next = await store.create(foreignAccount, requireCurrent: () {});
      expect(await store.read(), next);
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );

  test(
    'a start never reuses an intent that a pending clear deletes',
    () async {
      final original = await store.create(account);
      final delayed = _DelayedRepliesStorage()..records.addAll(storage.records);
      messenger.setMockMethodCallHandler(_channel, delayed.handle);
      // An unrelated read takes the first reply, so the clear's read is held.
      await store.read();
      final cleared = store.clear(original);
      await delayed.bReadEntered.future;
      delayed.writeCommitted.complete();
      await delayed.bSnapshotCaptured.future;

      // The clear has matched the stored intent; its delete has not run.
      // A start that waited for the clear and then wrote would park on the
      // held write, so the bound fails the assertion below instead of the
      // test timing out.
      final started = store
          .create(account)
          .timeout(const Duration(seconds: 5))
          .then<Object?>((intent) => intent, onError: (Object error) => error);
      // Unrefused, the start reads the matched intent while the clear waits.
      await pumpEventQueue();
      delayed.replyToB.complete();
      delayed.replyToA.complete();
      await cleared;

      expect(
        await started,
        isA<AccountErasureIntentPreWriteReadFailed>(),
        reason: 'A start reused the intent that a pending clear deleted.',
      );
      expect(delayed.records, isEmpty);
      expect(delayed.writes, 0);
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );
}

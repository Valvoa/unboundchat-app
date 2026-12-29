// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';

class _NeverCompletingBlobStore implements RemoteBlobStore {
  Future<T> _never<T>() => Completer<T>().future;

  @override
  Future<bool> ensureAvailable() => _never();

  @override
  Future<void> putObject(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  }) {
    return _never();
  }

  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) => _never();

  @override
  Future<void> deleteObjects(List<String> keys) => _never();

  @override
  Future<List<String>> listObjectKeys({required String prefix}) => _never();
}

class _DelayedDownloadBlobStore extends _NeverCompletingBlobStore {
  _DelayedDownloadBlobStore(this.delay);

  final Duration delay;

  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) async {
    await Future<void>.delayed(delay);
    return Uint8List.fromList([1, 2, 3]);
  }
}

class _SynchronouslyThrowingBlobStore extends _NeverCompletingBlobStore {
  @override
  Future<bool> ensureAvailable() {
    throw StateError('synchronous delegate failure');
  }
}

void main() {
  test(
    'bounded legacy operations fail instead of waiting indefinitely',
    () async {
      final store = BoundedRemoteBlobStore(
        _NeverCompletingBlobStore(),
        timeout: const Duration(milliseconds: 5),
      );

      for (final operation in <Future<Object?> Function()>[
        store.ensureAvailable,
        () => store.putObject('key', Uint8List(1)),
        () => store.getObject('key'),
        () => store.deleteObjects(const ['key']),
        () => store.listObjectKeys(prefix: 'prefix'),
      ]) {
        await expectLater(
          operation(),
          throwsA(
            isA<RemoteBlobStoreException>().having(
              (error) => error.cause,
              'cause',
              isA<TimeoutException>(),
            ),
          ),
        );
      }
    },
    timeout: const Timeout(Duration(seconds: 2)),
  );

  test('synchronous delegate errors are captured by the returned future', () {
    final store = BoundedRemoteBlobStore(_SynchronouslyThrowingBlobStore());

    final operation = store.ensureAvailable();

    return expectLater(operation, throwsA(isA<StateError>()));
  });

  test('legacy download deadline scales with the expected attachment size', () {
    final store = BoundedRemoteBlobStore(
      _DelayedDownloadBlobStore(const Duration(milliseconds: 12)),
      timeout: const Duration(milliseconds: 5),
      maxDownloadTimeout: const Duration(milliseconds: 50),
      minimumDownloadBytesPerSecond: 1000,
    );

    return expectLater(
      store.getObject('large-key', expectedSize: 20),
      completion(orderedEquals([1, 2, 3])),
    );
  });
}

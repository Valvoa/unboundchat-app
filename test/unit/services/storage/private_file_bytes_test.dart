// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/services/storage/private_files/private_file_bytes.dart';

Matcher _throwsCode(String code) => throwsA(
  isA<PrivateFileException>().having(
    (failure) => failure.errorCode,
    'errorCode',
    code,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('reads exact lengths across chunk boundaries', () async {
    final input = PrivateFileBytes(
      Stream.fromIterable([
        [1, 2],
        <int>[],
        [3, 4, 5],
      ]),
    );
    expect(await input.read(3), [1, 2, 3]);
    expect(await input.read(2), [4, 5]);
    expect(await input.read(1, allowEof: true), isNull);
    await input.cancel();
  });
  test('rejects a source event larger than the record bound', () async {
    final input = PrivateFileBytes(
      Stream.value(List<int>.filled(256 * 1024 + 1, 0)),
    );
    await expectLater(
      input.read(1),
      _throwsCode(AppErrorCode.privateFileSourceChunkTooLarge),
    );
    await input.cancel();
  });
  test(
    'a read after cancellation fails as cancelled, not as truncated',
    () async {
      final source = StreamController<List<int>>();
      source.add([1, 2]);
      final input = PrivateFileBytes(source.stream);
      expect(await input.read(1), [1]);
      await input.cancel();
      await expectLater(
        input.read(1),
        _throwsCode(AppErrorCode.privateFileSourceCancelled),
      );
      await source.close();
    },
  );
  test(
    'cancellation is memoised and reaches the source exactly once',
    () async {
      var cancels = 0;
      final source = StreamController<List<int>>(
        onCancel: () {
          cancels++;
        },
      );
      source.add([1, 2, 3]);
      final input = PrivateFileBytes(source.stream);
      expect(await input.read(1), [1]);
      // The memoised cancellation is awaited twice, never restarted.
      final first = input.cancel();
      final second = input.cancel();
      expect(identical(first, second), isTrue);
      await first;
      await second;
      expect(cancels, 1);
      await source.close();
    },
  );
}

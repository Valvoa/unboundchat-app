// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/native_dialog_scope.dart';

void main() {
  test(
    'nested dialogs keep independent owners, even on cancellation',
    () async {
      final first = Completer<String?>();
      final second = Completer<String?>();
      final a = NativeDialogScope.run(() => first.future);
      final b = NativeDialogScope.run(() => second.future);
      expect(NativeDialogScope.isActive, isTrue);
      first.complete(null);
      expect(await a, isNull);
      expect(NativeDialogScope.isActive, isTrue);
      second.complete('picked');
      expect(await b, 'picked');
      expect(NativeDialogScope.isActive, isFalse);
    },
  );

  test('a failed dialog releases its focus exemption', () async {
    await expectLater(
      NativeDialogScope.run<void>(() => throw StateError('synthetic dialog')),
      throwsStateError,
    );
    expect(NativeDialogScope.isActive, isFalse);
  });
}

// SPDX-License-Identifier: MIT
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:test/test.dart';
import 'package:unboundchat/core/storage/native_errno.dart';

DynamicLibrary _libc() => Platform.isLinux
    ? DynamicLibrary.open('libc.so.6')
    : DynamicLibrary.process();

void main() {
  test('every ABI maps to its C library errno symbol or refuses', () {
    for (final abi in Abi.values) {
      final name = abi.toString();
      if (name.startsWith('android')) {
        expect(errnoLocationSymbol(abi), '__errno', reason: name);
      } else if (name.startsWith('linux')) {
        expect(errnoLocationSymbol(abi), '__errno_location', reason: name);
      } else if (name.startsWith('macos') || name.startsWith('ios')) {
        expect(errnoLocationSymbol(abi), '__error', reason: name);
      } else {
        expect(
          () => errnoLocationSymbol(abi),
          throwsUnsupportedError,
          reason: name,
        );
      }
    }
  });

  test('bind fetches the location once; each value is one fresh load', () {
    final cell = calloc<Int>();
    addTearDown(() => calloc.free(cell));
    var fetches = 0;
    final errno = NativeErrno.bind(() {
      fetches++;
      return cell;
    });
    expect(fetches, 1);
    cell.value = 9;
    expect(errno.value, 9);
    cell.value = 11;
    expect(errno.value, 11);
    expect(fetches, 1);
  });

  test(
    'a leaf reading sees the failed call errno, and getpid leaves it alone',
    () async {
      // A fresh isolate: the reader is bound and warmed there, as in the lock.
      final readings = await Isolate.run(() {
        final libc = _libc();
        final close = libc.lookupFunction<Int Function(Int), int Function(int)>(
          'close',
          isLeaf: true,
        );
        final getpid = libc.lookupFunction<Int Function(), int Function()>(
          'getpid',
          isLeaf: true,
        );
        final errno = NativeErrno.bind(
          lookupErrnoLocation(libc, Abi.current()),
        );
        final closed = close(-1);
        final afterClose = errno.value;
        getpid();
        final afterGetpid = errno.value;
        return (
          closed: closed,
          afterClose: afterClose,
          afterGetpid: afterGetpid,
        );
      });
      expect(readings.closed, -1);
      // EBADF is 9 on Linux, Android and Darwin.
      expect(readings.afterClose, 9);
      expect(readings.afterGetpid, 9);
    },
    skip: Platform.isLinux || Platform.isMacOS ? false : 'Unix C library only',
  );
}

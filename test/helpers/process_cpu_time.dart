// SPDX-License-Identifier: MIT
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// CPU consumed by this process (all threads), excluding scheduler and I/O wait.
/// POSIX defines CLOCKS_PER_SEC as one million; Windows exposes 100 ns FILETIME.
Duration processCpuTime() {
  if (!Platform.isWindows) {
    final clock = DynamicLibrary.process()
        .lookupFunction<Long Function(), int Function()>('clock');
    final ticks = clock();
    if (ticks == -1) throw StateError('Process CPU clock unavailable');
    return Duration(microseconds: ticks);
  }
  final kernel = DynamicLibrary.open('kernel32.dll');
  final current = kernel
      .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'GetCurrentProcess',
      );
  final times = kernel
      .lookupFunction<
        Int32 Function(
          Pointer<Void>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        ),
        int Function(
          Pointer<Void>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        )
      >('GetProcessTimes');
  final values = calloc<Uint64>(4);
  try {
    if (times(current(), values, values + 1, values + 2, values + 3) == 0) {
      throw StateError('Process CPU clock unavailable');
    }
    return Duration(microseconds: (values[2] + values[3]) ~/ 10);
  } finally {
    calloc.free(values);
  }
}

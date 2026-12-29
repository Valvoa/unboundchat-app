// SPDX-License-Identifier: MIT
import 'dart:ffi';

/// The C library symbol that returns the calling thread's errno location.
///
/// Bionic exports `__errno`, glibc `__errno_location` and Darwin `__error`.
/// Other ABIs have no qualified native errno reader.
String errnoLocationSymbol(Abi abi) => switch (abi) {
  Abi.androidArm ||
  Abi.androidArm64 ||
  Abi.androidIA32 ||
  Abi.androidX64 ||
  Abi.androidRiscv64 => '__errno',
  Abi.linuxArm ||
  Abi.linuxArm64 ||
  Abi.linuxIA32 ||
  Abi.linuxX64 ||
  Abi.linuxRiscv32 ||
  Abi.linuxRiscv64 => '__errno_location',
  Abi.macosArm64 ||
  Abi.macosX64 ||
  Abi.iosArm ||
  Abi.iosArm64 ||
  Abi.iosX64 => '__error',
  _ => throw UnsupportedError('No native errno reader for this ABI'),
};

/// Looks up [library]'s errno location function as a leaf call: it only
/// returns a thread-local address, so it never needs a VM transition.
Pointer<Int> Function() lookupErrnoLocation(DynamicLibrary library, Abi abi) =>
    library.lookupFunction<Pointer<Int> Function(), Pointer<Int> Function()>(
      errnoLocationSymbol(abi),
      isLeaf: true,
    );

/// Reads the calling thread's errno through a pointer fetched before the
/// native call whose result it explains.
///
/// Dart offers no errno capture inside an FFI call. Fetching the pointer and
/// compiling the load in advance leaves only the return from that native call
/// between the call and its reading; nothing else runs native code there.
///
/// errno is per OS thread, and an isolate changes threads only between
/// event-loop turns. Bind and read within one synchronous block; never keep a
/// reader across an `await`.
final class NativeErrno {
  NativeErrno._(this._location);

  /// Fetches this thread's errno pointer now and runs one load through
  /// [value], so the first reading after a native call compiles nothing.
  factory NativeErrno.bind(Pointer<Int> Function() location) {
    final reader = NativeErrno._(location());
    // Warming load: its value explains no call and is discarded.
    reader.value;
    return reader;
  }

  final Pointer<Int> _location;

  /// One load of errno. Read it as the very next statement after the native
  /// call it explains, before any allocation, free or other native call.
  int get value => _location.value;
}

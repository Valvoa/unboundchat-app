// SPDX-License-Identifier: MIT
import 'dart:ffi';

/// Internal native-open flags selected from the ABI's actual kernel headers.
/// ARM Linux/bionic uses O_NOFOLLOW=1<<15; x86/generic uses 1<<17.
/// Source references: Linux arch/{arm,arm64}/include/uapi/asm/fcntl.h and
/// bionic libc/kernel/uapi/asm-{arm,arm64}/asm/fcntl.h. This pure selector does
/// not constitute physical platform qualification of the complete protocol.
int linuxOwnershipLockOpenFlags(Abi abi) {
  final noFollow = switch (abi) {
    Abi.linuxArm ||
    Abi.linuxArm64 ||
    Abi.androidArm ||
    Abi.androidArm64 => 1 << 15,
    Abi.linuxIA32 ||
    Abi.linuxX64 ||
    Abi.linuxRiscv64 ||
    Abi.androidIA32 ||
    Abi.androidX64 => 1 << 17,
    _ => throw UnsupportedError('Unsupported Linux ownership lock ABI'),
  };
  // O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK. Never O_CREAT/varargs mode.
  return 2 | noFollow | (1 << 19) | (1 << 11);
}

// SPDX-License-Identifier: MIT
import 'dart:ffi';

import 'package:test/test.dart';
import 'package:unboundchat/core/storage/owned_file_lock_flags.dart';

void main() {
  test('Linux and bionic ARM use their own no-follow bit', () {
    for (final abi in [
      Abi.linuxArm,
      Abi.linuxArm64,
      Abi.androidArm,
      Abi.androidArm64,
    ]) {
      expect(linuxOwnershipLockOpenFlags(abi), 0x88802, reason: abi.toString());
      expect(
        linuxOwnershipLockOpenFlags(abi) & 0x20000,
        0,
        reason: 'ARM bit17 is O_LARGEFILE, not O_NOFOLLOW',
      );
    }
  });

  test('Linux and bionic x86/generic use no-follow bit17', () {
    for (final abi in [
      Abi.linuxIA32,
      Abi.linuxX64,
      Abi.linuxRiscv64,
      Abi.androidIA32,
      Abi.androidX64,
    ]) {
      expect(linuxOwnershipLockOpenFlags(abi), 0xa0802, reason: abi.toString());
    }
  });

  test('other ABIs cannot accidentally use Linux flags', () {
    for (final abi in [Abi.macosArm64, Abi.iosArm64, Abi.windowsX64]) {
      expect(() => linuxOwnershipLockOpenFlags(abi), throwsUnsupportedError);
    }
  });
}

// SPDX-License-Identifier: MIT
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart' as win32;

import 'desktop_store_file.dart';

/// The same user-scoped DPAPI blob as flutter_secure_storage_windows 4.1.0,
/// with no description, optional entropy or flags.
class WindowsDataProtection {
  const WindowsDataProtection();

  // The store rejects empty input first. Only the blob varies, so 87 also
  // identifies damaged input. NTE_BAD_KEY_STATE means that this Windows
  // profile does not have the key: the file came from another computer, or
  // Windows was reinstalled. Start fresh asks, checks again and keeps the file.
  // Keep every other refusal retryable.
  static DesktopStoreFailure decryptionFailure(int code) => DesktopStoreFailure(
    code == win32.ERROR_INVALID_DATA ||
            code == win32.ERROR_INVALID_PARAMETER ||
            code == 0x80090005 ||
            code == 0x8009000B
        ? 'dpapi_bad_data'
        : 'dpapi_refused',
    windowsError: code,
  );

  Uint8List unprotect(Uint8List bytes) => _convert(bytes, protect: false);

  Uint8List protect(Uint8List bytes) => _convert(bytes, protect: true);

  Uint8List _convert(Uint8List bytes, {required bool protect}) => using((
    arena,
  ) {
    final input = arena<win32.CRYPT_INTEGER_BLOB>();
    final output = arena<win32.CRYPT_INTEGER_BLOB>();
    final buffer = arena<Uint8>(bytes.length);
    final copy = buffer.asTypedList(bytes.length)..setAll(0, bytes);
    input.ref
      ..cbData = bytes.length
      ..pbData = buffer;
    try {
      final nil = nullptr;
      // Resolve the lazy binding before DPAPI sets the thread error.
      win32.GetLastError();
      final result = protect
          ? win32.CryptProtectData(input, nil, nil, nil, nil, 0, output)
          : win32.CryptUnprotectData(input, nil, nil, nil, nil, 0, output);
      if (result == 0) {
        final code = win32.GetLastError();
        if (protect) throw DesktopStoreFailure('protect', windowsError: code);
        // VM work between FFI calls can clear the error. Only decryption
        // is safe to repeat once when Windows appeared to return no error.
        if (code != 0) throw decryptionFailure(code);
        if (win32.CryptUnprotectData(input, nil, nil, nil, nil, 0, output) ==
            0) {
          throw decryptionFailure(win32.GetLastError());
        }
      }
      final data = output.ref.pbData;
      if (data == nullptr) throw const DesktopStoreFailure('dpapi_output');
      final view = data.asTypedList(output.ref.cbData);
      try {
        return Uint8List.fromList(view);
      } finally {
        if (!protect) view.fillRange(0, view.length, 0);
        win32.LocalFree(data);
      }
    } finally {
      if (protect) copy.fillRange(0, copy.length, 0);
    }
  });
}

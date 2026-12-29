// SPDX-License-Identifier: MIT
import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

/// Service to access Windows clipboard for file paths (CF_HDROP format).
/// This is needed because the pasteboard package doesn't support Windows file paths.
class WindowsClipboardService {
  /// Get file paths from Windows clipboard (CF_HDROP format).
  /// Returns empty list if no files in clipboard or on non-Windows platforms.
  static List<String> getFilePathsFromClipboard() {
    if (!Platform.isWindows) return [];

    final filePaths = <String>[];

    // Open the clipboard
    if (OpenClipboard(NULL) == 0) {
      return filePaths;
    }

    try {
      // Check if CF_HDROP format is available
      if (IsClipboardFormatAvailable(CF_HDROP) == 0) {
        return filePaths;
      }

      // Get the clipboard data
      final hDrop = GetClipboardData(CF_HDROP);
      if (hDrop == 0) {
        return filePaths;
      }

      // Get the number of files
      final fileCount = DragQueryFile(hDrop, 0xFFFFFFFF, nullptr, 0);
      if (fileCount == 0) {
        return filePaths;
      }

      // Get each file path
      for (var i = 0; i < fileCount; i++) {
        // Get the required buffer size
        final bufferSize = DragQueryFile(hDrop, i, nullptr, 0) + 1;
        final buffer = wsalloc(bufferSize);

        try {
          final charsCopied = DragQueryFile(hDrop, i, buffer, bufferSize);
          if (charsCopied > 0) {
            final path = buffer.toDartString();
            if (path.isNotEmpty) {
              filePaths.add(path);
            }
          }
        } finally {
          free(buffer);
        }
      }
    } finally {
      CloseClipboard();
    }

    return filePaths;
  }
}

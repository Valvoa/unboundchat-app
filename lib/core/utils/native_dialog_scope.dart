// SPDX-License-Identifier: MIT
/// Tracks the exact platform call that temporarily takes focus from our
/// desktop window. Callers must wrap only the dialog, not subsequent file I/O.
abstract final class NativeDialogScope {
  static int _open = 0;

  /// Whether one of our native dialogs is awaiting a result.
  static bool get isActive => _open > 0;

  /// Holds a focus exemption until [show] settles, including cancellation
  /// and errors. Independent or nested dialogs each retain their own owner.
  static Future<T> run<T>(Future<T> Function() show) async {
    _open++;
    try {
      return await show();
    } finally {
      _open--;
    }
  }
}

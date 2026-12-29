// SPDX-License-Identifier: MIT
import 'package:shared_preferences/shared_preferences.dart';

/// Durable device-scoped storage for the pending remote-telemetry document.
///
/// The analytics service owns encoding, validation, and retention policy. The
/// store deliberately exposes only one opaque document so tests can exercise
/// process restarts and corrupt state without platform IO.
abstract interface class TelemetryBufferStore {
  Future<String?> read();

  Future<void> write(String encoded);

  Future<void> delete();
}

/// Stores the bounded telemetry document beside the existing device-scoped
/// analytics consent and token-bucket preferences.
final class SharedPreferencesTelemetryBufferStore
    implements TelemetryBufferStore {
  SharedPreferencesTelemetryBufferStore(this._preferences);

  static const String preferenceKey = 'analytics_pending_log_buffer_v1';

  final SharedPreferences _preferences;

  @override
  Future<String?> read() async => _preferences.getString(preferenceKey);

  @override
  Future<void> write(String encoded) async {
    final succeeded = await _preferences.setString(preferenceKey, encoded);
    if (!succeeded) {
      throw StateError('Telemetry buffer preference write was rejected');
    }
  }

  @override
  Future<void> delete() async {
    final succeeded = await _preferences.remove(preferenceKey);
    if (!succeeded && _preferences.containsKey(preferenceKey)) {
      throw StateError('Telemetry buffer preference delete was rejected');
    }
  }
}

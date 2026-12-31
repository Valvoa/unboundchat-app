// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

// The locked plugin supplies its platform interface.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import '../../core/local_data/local_data_identity.dart';
import 'desktop_store_file.dart';

// Only removing an absent key returns null. A retained batch must still publish.
typedef _Edit = Object? Function(Map<String, Object>);

final class _Batch {
  _Batch(this.restore);
  final bool restore;
  final edits = <_Edit>[];
  late final Future<bool> result;
}

/// The app uses the legacy SharedPreferences API with the default prefix.
final class DesktopPreferences extends SharedPreferencesStorePlatform {
  static void register() {
    DesktopStore.startup = Stopwatch();
    SharedPreferencesStorePlatform.instance = DesktopPreferences();
  }

  static bool get isRegistered =>
      SharedPreferencesStorePlatform.instance is DesktopPreferences;

  static Future<void> eraseUnreadable({bool requiredForErasure = false}) async {
    if (!isRegistered) return;
    try {
      await DesktopStore.preferences.run(
        'erase',
        (file) => file.eraseUnreadable(),
      );
    } on DesktopStoreFailure {
      // DesktopStore.run logged it. Retry at the next session change.
      if (requiredForErasure) rethrow;
    }
  }

  // Restore owns a durable rollback journal. Its rejected edits must never
  // be carried forward by the next unrelated save or the first rollback.
  static Future<bool> restore(Future<bool> Function() save) =>
      isRegistered ? runZoned(save, zoneValues: {_journal: true}) : save();
  static final _journal = Object();

  _Batch? _pending;
  final _unpublished = <_Batch>[];

  Future<Map<String, Object>> _load(DesktopStoreFile file) async {
    final bytes = await file.read();
    if (bytes == null) return {};
    try {
      final data = jsonDecode(utf8.decode(bytes));
      if (data is Map<String, dynamic> &&
          data.values.every((value) => value != null)) {
        return Map<String, Object>.from(data);
      }
      // log-hygiene: ignore decoder input, setAsidePreferences reports a fixed reason
    } on FormatException {
      // Invalid UTF-8 and truncated JSON follow the same path as a bad map.
    }
    final reset = <String, Object>{'flutter.$desktopSettingsLostKey': true};
    await file.setAsidePreferences(bytes, utf8.encode(jsonEncode(reset)));
    return reset;
  }

  @override
  Future<Map<String, Object>> getAll() {
    _pending = null; // Later edits may not join a batch ahead of this read.
    return DesktopStore.preferences.run(
      'read',
      (file) async =>
          (await _load(file))
            ..removeWhere((key, _) => !key.startsWith('flutter.')),
    );
  }

  Future<bool> _update(_Edit edit) {
    final journal = Zone.current[_journal] == true;
    final pending = _pending;
    if (pending != null && pending.restore == journal) {
      pending.edits.add(edit);
      return pending.result;
    }
    final batch = _pending = _Batch(journal)..edits.add(edit);
    _unpublished.add(batch);
    return batch.result = _commit(batch);
  }

  Future<bool> _commit(_Batch batch) async {
    try {
      await DesktopStore.preferences.run('save', (file) async {
        final data = await _load(file);
        if (identical(_pending, batch)) _pending = null;
        final count = _unpublished.indexOf(batch) + 1;
        var changed = count > 1;
        for (final queued in _unpublished.take(count)) {
          for (final edit in queued.edits) {
            if (edit(data) != null) changed = true;
          }
        }
        if (changed) await file.publish(utf8.encode(jsonEncode(data)));
        _unpublished.removeRange(0, count);
      });
      return true;
      // log-hygiene: ignore DesktopStore.run reports the failure before returning false
    } on DesktopStoreFailure {
      if (batch.restore) _unpublished.remove(batch);
      return false;
    } finally {
      if (identical(_pending, batch)) _pending = null;
    }
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    final snapshot = value is List<String> ? List<String>.of(value) : value;
    return _update((data) => data[key] = snapshot);
  }

  @override
  Future<bool> remove(String key) => _update((data) => data.remove(key));

  @override
  Future<bool> clear() => _update(
    (data) => data..removeWhere((key, _) => key.startsWith('flutter.')),
  );
}

// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;

// The platform interface is supplied by the locked secure storage plugin.
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';

import 'desktop_store_file.dart';
import 'windows_data_protection.dart';

/// Replaces only the Windows Dart platform. The native channel still owns
/// pre-DPAPI records. Retire those only after their replacement is durable.
final class WindowsSecureStore extends FlutterSecureStoragePlatform {
  WindowsSecureStore({
    WindowsDataProtection protection = const WindowsDataProtection(),
    FlutterSecureStoragePlatform? legacy,
  }) : _protection = protection,
       _legacy = legacy ?? MethodChannelFlutterSecureStorage();

  static void register() {
    FlutterSecureStoragePlatform.instance = WindowsSecureStore();
  }

  static Future<void> eraseUnreadable() async {
    if (FlutterSecureStoragePlatform.instance is! WindowsSecureStore) return;
    await DesktopStore.protected.run(
      'erase',
      (file) => file.eraseProtectedArchives(),
    );
  }

  final WindowsDataProtection _protection;
  final FlutterSecureStoragePlatform _legacy;

  bool _compatible(Map<String, String> options) =>
      options['useBackwardCompatibility'] != 'false';

  // Auth is the first secure consumer. Check the file without attempting
  // legacy import or exposing any decrypted entry to the startup surface.
  Future<Future<bool> Function()?> checkForRecovery() async {
    Uint8List? snapshot;
    try {
      await DesktopStore.protected.run('read', (file) async {
        snapshot = await file.read();
        if (snapshot != null) _decode(snapshot!);
      });
      return null;
    } on DesktopStoreFailure catch (failure) {
      if (!failure.damaged) rethrow;
      // A retry or a restored profile cancels this consent.
      return () => DesktopStore.protected.run('set_aside', (file) async {
        final current = await file.read();
        if (current == null || !listEquals(current, snapshot)) return false;
        try {
          _decode(current);
          return false;
        } on DesktopStoreFailure catch (failure) {
          if (!failure.damaged) rethrow;
          await file.setAsideProtected();
          return true;
        }
      });
    }
  }

  Future<Map<String, String>> _load(DesktopStoreFile file) async {
    final encrypted = await file.read();
    return encrypted == null ? {} : _decode(encrypted);
  }

  Map<String, String> _decode(Uint8List encrypted) {
    // A profile may be temporarily unavailable. Leave every nonempty blob
    // in place and retry decryption on the next operation, including writes.
    const unreadable = DesktopStoreFailure('unreadable_protected');
    if (encrypted.isEmpty) throw unreadable;
    final bytes = _protection.unprotect(encrypted);
    try {
      final data = jsonDecode(utf8.decode(bytes));
      if (data is! Map<String, dynamic>) throw unreadable;
      return {
        for (final entry in data.entries)
          if (entry.value is String) entry.key: entry.value as String,
      };
    } on FormatException {
      throw unreadable;
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  Future<void> _save(DesktopStoreFile file, Map<String, String> data) {
    final bytes = utf8.encode(jsonEncode(data));
    try {
      return file.publish(_protection.protect(bytes));
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) => DesktopStore.protected.run('read', (file) async {
    final data = await _load(file);
    if (_compatible(options)) {
      if (!data.containsKey(key)) {
        final old = await _legacy.read(key: key, options: options);
        if (old == null || file.readOnly) return old;
        data[key] = old;
        await _save(file, data);
      }
      if (!file.readOnly) await _legacy.delete(key: key, options: options);
    }
    return data[key];
  });

  @override
  Future<Map<String, String>> readAll({required Map<String, String> options}) =>
      DesktopStore.protected.run('read_all', (file) async {
        final data = await _load(file);
        if (_compatible(options)) {
          final old = await _legacy.readAll(options: options);
          if (old.isNotEmpty) {
            for (final entry in old.entries) {
              data.putIfAbsent(entry.key, () => entry.value);
            }
            if (file.readOnly) return data;
            await _save(file, data);
            await _legacy.deleteAll(options: options);
          }
        }
        return data;
      });

  @override
  Future<bool> containsKey({
    required String key,
    required Map<String, String> options,
  }) => DesktopStore.protected.run('contains', (file) async {
    final data = await _load(file);
    return data.containsKey(key) ||
        (_compatible(options) &&
            await _legacy.containsKey(key: key, options: options));
  });

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) => DesktopStore.protected.run('write', (file) async {
    final data = await _load(file);
    data[key] = value;
    await _save(file, data);
    if (_compatible(options)) await _legacy.delete(key: key, options: options);
  });

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) => DesktopStore.protected.run('delete', (file) async {
    final data = await _load(file);
    if (data.remove(key) != null) await _save(file, data);
    if (_compatible(options)) await _legacy.delete(key: key, options: options);
  });

  @override
  Future<void> deleteAll({required Map<String, String> options}) =>
      DesktopStore.protected.run('delete_all', (file) async {
        await _load(file); // Never erase an unreadable generation.
        await _save(file, {});
        if (_compatible(options)) await _legacy.deleteAll(options: options);
      });
}

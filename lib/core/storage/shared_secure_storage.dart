// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../errors/exceptions.dart';

/// Owns the policy of the plugin's default native preference file.
///
/// Android caches the first configuration per file, across Dart store objects.
/// Every default-file caller must use this owner, including background engines.
/// Apple namespaces/accessibility remain selectable without changing Android's
/// shared policy. Per-operation Android overrides cannot enable destructive reset.
final class SharedSecureStorage extends FlutterSecureStorage {
  const SharedSecureStorage({
    super.iOptions,
    super.mOptions,
    super.wOptions = const WindowsOptions(useBackwardCompatibility: true),
  }) : super(aOptions: androidOptions);

  static const androidOptions = AndroidOptions(resetOnError: false);
  static const standard = SharedSecureStorage();

  @visibleForTesting
  static bool? debugIsWindowsOverride;

  /// Replaces the Windows store-file open probe; must throw like [File.open].
  @visibleForTesting
  static Future<void> Function()? debugOpenWindowsStoreOverride;

  static bool get _isWindows =>
      debugIsWindowsOverride ?? (!kIsWeb && Platform.isWindows);

  static Future<void> _windowsFileTail = Future<void>.value();

  /// Runs one plugin operation against the Windows app-wide storage file.
  ///
  /// Compatibility reads can also rewrite the file. Adapters with their own
  /// platform options use this same queue for each direct plugin call.
  static Future<T> serializeWindowsOperation<T>(
    Future<T> Function() operation,
  ) {
    if (!_isWindows) return operation();

    final previous = _windowsFileTail;
    final settled = Completer<void>();
    _windowsFileTail = settled.future;
    return previous.then((_) async {
      try {
        return await operation();
      } finally {
        settled.complete();
      }
    });
  }

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) => _observeRead(
    'read',
    _slotKind(key),
    () => super.read(
      key: key,
      iOptions: iOptions,
      aOptions: androidOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    ),
  );

  @override
  Future<Map<String, String>> readAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) => _observeRead(
    'read_all',
    'all',
    () => super.readAll(
      iOptions: iOptions,
      aOptions: androidOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    ),
  );

  @override
  Future<bool> containsKey({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) => _observeRead(
    'contains_key',
    _slotKind(key),
    () => super.containsKey(
      key: key,
      iOptions: iOptions,
      aOptions: androidOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    ),
  );

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) => serializeWindowsOperation(
    () => super.write(
      key: key,
      value: value,
      iOptions: iOptions,
      aOptions: androidOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    ),
  );

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) => serializeWindowsOperation(
    () => super.delete(
      key: key,
      iOptions: iOptions,
      aOptions: androidOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    ),
  );

  @override
  Future<void> deleteAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) => serializeWindowsOperation(
    () => super.deleteAll(
      iOptions: iOptions,
      aOptions: androidOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    ),
  );

  // Only fixed kinds leave this boundary; physical names contain account and
  // binding identifiers and must never be exported, even for unknown slots.
  static String _slotKind(String key) {
    if (key.endsWith('e2e_device_keys_v1')) return 'device_keys';
    if (key.endsWith('e2e_gateways_v1')) return 'gateway_registry';
    if (key.contains('.e2e_v1.')) {
      if (key.endsWith('.authority')) return 'binding_authority';
      if (key.endsWith('.addCodeRejection')) return 'add_code_rejection';
      if (key.endsWith('.state')) return 'protocol_state';
    }
    if (key.endsWith('database_encryption_key_v1')) return 'database_key';
    if (key.contains('api_key_')) return 'api_credential';
    return 'unknown';
  }

  Future<T> _observeRead<T>(
    String operation,
    String slotKind,
    Future<T> Function() read,
  ) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.storageSecureStorageReadStarted,
      fields: {
        'operation': LogValue.token(operation),
        'slotKind': LogValue.token(slotKind),
        'resetOnError': LogValue.flag(false),
      },
    );
    try {
      final value = await serializeWindowsOperation(() async {
        final result = await read();
        final absent = switch (result) {
          null || false => true,
          Map<String, String>(isEmpty: true) => true,
          _ => false,
        };
        if (absent && _isWindows) await _requireReadableWindowsStore();
        return result;
      });
      AppLogger.instance.event(
        LogEvents.storageSecureStorageReadOk,
        fields: {
          'operation': LogValue.token(operation),
          'slotKind': LogValue.token(slotKind),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return value;
    } on Object catch (error, stack) {
      final timedOut = error is TimeoutException;
      AppLogger.instance.event(
        timedOut
            ? LogEvents.storageSecureStorageReadTimedOut
            : LogEvents.storageSecureStorageReadFailed,
        fields: {
          'operation': LogValue.token(operation),
          'slotKind': LogValue.token(slotKind),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'errorCode': LogValue.errorCode(
            timedOut
                ? AppErrorCode.secureStorageReadTimedOut
                : AppErrorCode.secureStorageReadFailed,
          ),
        },
        error: error,
        stackTrace: stack,
      );
      rethrow;
    }
  }

  // The Windows plugin reports an unreadable DPAPI file (for example a sharing
  // violation) as an empty store. Only a missing file confirms absence.
  static Future<void> _requireReadableWindowsStore() async {
    try {
      await (debugOpenWindowsStoreOverride ?? _openWindowsStore)();
    } on FileSystemException catch (error) {
      if (error is PathNotFoundException) return;
      // The OS error carries the private path; do not export it.
      throw const _WindowsSecureStoreUnreadable();
    }
  }

  static Future<void> _openWindowsStore() async {
    final support = await getApplicationSupportDirectory();
    final file = File(p.join(support.path, 'flutter_secure_storage.dat'));
    final handle = await file.open(mode: FileMode.read);
    await handle.close();
  }
}

final class _WindowsSecureStoreUnreadable
    with LoggableError
    implements Exception {
  const _WindowsSecureStoreUnreadable();

  @override
  String get errorCode => AppErrorCode.secureStorageReadFailed;
}

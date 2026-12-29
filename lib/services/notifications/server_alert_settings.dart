// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../core/local_data/local_data_identity.dart';
import '../e2e/device_key_store.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Device-local delivery choice. The relay must still check current paid rights
/// on registration and on delivery. This cache is never service authority.
final class ServerAlertSettings {
  ServerAlertSettings({
    required LocalDataIdentity identity,
    FlutterSecureStorage storage = DeviceKeyStore.platformStorage,
  }) : _storage = storage,
       _key = 'unboundchat.${identity.namespace ?? 'guest'}.server_alerts_v1';
  final FlutterSecureStorage _storage;
  final String _key;
  static final _updates = <String, Future<void>>{};

  Future<({bool enabled, bool paid})> read() async {
    final raw = await _storage.read(key: _key);
    if (raw == null) return (enabled: true, paid: false);
    final value = jsonDecode(raw) as Map<String, dynamic>;
    if (value['enabled'] is! bool || value['paid'] is! bool) {
      throw const FormatException('Alert settings unavailable');
    }
    return (enabled: value['enabled'] as bool, paid: value['paid'] as bool);
  }

  Future<void> setPaid(bool paid) => _update(paid: paid);
  Future<void> setEnabled(bool enabled) => _update(enabled: enabled);

  Future<void> _update({bool? enabled, bool? paid}) async {
    final priorWork = _updates[_key];
    final release = Completer<void>();
    _updates[_key] = release.future;
    AppLogger.instance.event(
      LogEvents.apiServerAlertStarted,
      fields: {'operation': LogValue.token('settings')},
    );
    try {
      if (priorWork != null) await priorWork;
      final prior = await read();
      final next = (
        enabled: enabled ?? prior.enabled,
        paid: paid ?? prior.paid,
      );
      await _storage.write(
        key: _key,
        value: jsonEncode({'enabled': next.enabled, 'paid': next.paid}),
      );
      AppLogger.instance.event(
        LogEvents.apiServerAlertOk,
        fields: {
          'operation': LogValue.token('settings'),
          'enabled': LogValue.flag(next.enabled),
          'paid': LogValue.flag(next.paid),
        },
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiServerAlertFailed,
        fields: {
          'operation': LogValue.token('settings'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      throw StateError('Alert settings unavailable');
    } finally {
      release.complete();
      if (identical(_updates[_key], release.future)) {
        unawaited(_updates.remove(_key));
      }
    }
  }
}

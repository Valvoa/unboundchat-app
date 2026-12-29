// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'service_grant.dart';

enum CloudGrantConfigurationState { configured, unconfigured, invalid }

/// Build configuration is immutable and shared by foreground/headless owners.
/// An absent rollout key map is an expected mode, not a failed async read.
final processCloudGrantConfiguration = CloudGrantConfiguration.parse(
  const String.fromEnvironment(
    'UNBOUND_CLOUD_GRANT_PUBLIC_KEYS',
    defaultValue: '{}',
  ),
);

/// The grant verification keys this build was given, resolved once: keys
/// present, none given (Cloud stays Free without trying), or malformed.
final class CloudGrantConfiguration {
  CloudGrantConfiguration._(this.state, this.keys, [this._error]);

  factory CloudGrantConfiguration.parse(String raw) {
    try {
      return CloudGrantConfiguration.fromKeys(
        Map<String, String>.from(jsonDecode(raw) as Map),
      );
      // log-hygiene: ignore observe() reports this process configuration error.
    } on Object catch (error) {
      return CloudGrantConfiguration._(
        CloudGrantConfigurationState.invalid,
        const {},
        error,
      );
    }
  }

  factory CloudGrantConfiguration.fromKeys(Map<String, String> keys) {
    try {
      for (final entry in keys.entries) {
        if (entry.key.isEmpty || cloudDecode64(entry.value).length != 32) {
          throw const FormatException('Cloud verification key invalid');
        }
      }
      return CloudGrantConfiguration._(
        keys.isEmpty
            ? CloudGrantConfigurationState.unconfigured
            : CloudGrantConfigurationState.configured,
        Map.unmodifiable(keys),
      );
      // log-hygiene: ignore observe() reports this process configuration error.
    } on Object catch (error) {
      return CloudGrantConfiguration._(
        CloudGrantConfigurationState.invalid,
        const {},
        error,
      );
    }
  }

  final CloudGrantConfigurationState state;
  final Map<String, String> keys;
  final Object? _error;
  bool _observed = false;

  bool get canAcquire => state == CloudGrantConfigurationState.configured;

  void observe() {
    if (_observed) return;
    _observed = true;
    if (_error case final Object error) {
      AppLogger.instance.event(
        LogEvents.subscriptionCloudGrantConfigFailed,
        fields: {
          'state': LogValue.name(state),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.cloudGrantConfigInvalid),
        },
      );
    } else {
      AppLogger.instance.event(
        LogEvents.subscriptionCloudGrantConfigObserved,
        fields: {'state': LogValue.name(state)},
      );
    }
  }
}

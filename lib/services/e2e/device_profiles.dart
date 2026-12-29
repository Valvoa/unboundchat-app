// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/errors/exceptions.dart';
import '../hermes/hermes_relay_protocol.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'protocol/protocol.dart';

const deviceProfilesCapability = 'device_profiles_v1';
const devicePlatforms = {'android', 'ios', 'macos', 'windows', 'linux'};

String cleanDeviceName(String value) => String.fromCharCodes(
  value.replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f]'), '').trim().runes.take(64),
);

/// Display metadata never grants membership or signing authority.
final class DeviceProfile {
  const DeviceProfile({
    required this.id,
    this.name,
    this.platform,
    this.addedAt,
    this.lastSeenAt,
  });
  final String id;
  final String? name, platform;
  final DateTime? addedAt, lastSeenAt;

  factory DeviceProfile.fromJson(Map<String, dynamic> body) {
    if (body.keys.any(
      (k) =>
          !{'id', 'name', 'platform', 'added_at', 'last_seen_at'}.contains(k),
    )) {
      protocolFail('invalid_shape');
    }
    requireHex(body['id'], 16);
    final name = body['name'];
    if (name != null &&
        (name is! String ||
            name.isEmpty ||
            name.runes.length > 64 ||
            cleanDeviceName(name) != name)) {
      protocolFail('invalid_shape');
    }
    final platform = body['platform'];
    if (platform != null && !devicePlatforms.contains(platform)) {
      protocolFail('invalid_shape');
    }
    DateTime? time(String key) {
      final value = body[key];
      if (value == null) return null;
      requireInteger(value, 0);
      if (value > 8640000000000000) protocolFail('invalid_shape');
      return DateTime.fromMillisecondsSinceEpoch(value as int);
    }

    return DeviceProfile(
      id: body['id'] as String,
      name: name as String?,
      platform: platform as String?,
      addedAt: time('added_at'),
      lastSeenAt: time('last_seen_at'),
    );
  }
}

/// Sanitizes and validates this device's opt-in display metadata before it can
/// be published to a paired connector.
final class LocalDeviceProfile {
  LocalDeviceProfile(String name, this.platform)
    : name = cleanDeviceName(name) {
    if (this.name.isEmpty || !devicePlatforms.contains(platform)) {
      protocolFail('invalid_shape');
    }
  }
  final String name, platform;
  Map<String, dynamic> toJson() => {'name': name, 'platform': platform};
}

/// Reads only OS identity; no preference, database or telemetry copy is made.
Future<LocalDeviceProfile> readLocalDeviceProfile() async {
  final info = DeviceInfoPlugin();
  final platform = Platform.operatingSystem;
  final name = switch (platform) {
    'android' => (await info.androidInfo).model,
    'ios' => (await info.iosInfo).modelName,
    'macos' => (await info.macOsInfo).computerName,
    'windows' => (await info.windowsInfo).computerName,
    'linux' => Platform.localHostname,
    _ => throw const FormatException('unsupported_operation'),
  };
  return LocalDeviceProfile(name, platform);
}

Future<LocalDeviceProfile?> loadLocalDeviceProfile(
  Future<LocalDeviceProfile> Function() read,
) async {
  final watch = Stopwatch()..start();
  AppLogger.instance.event(
    LogEvents.apiDeviceProfilesStarted,
    fields: {'stage': LogValue.token('local')},
  );
  try {
    final local = await bounded(
      read(),
      within: InteractionBudgets.hermesRead,
      onTimeout: LogEvents.apiDeviceProfilesTimedOut,
      fields: {
        'stage': LogValue.token('local'),
        'errorCode': LogValue.errorCode(AppErrorCode.providerTimeout),
      },
    );
    AppLogger.instance.event(
      LogEvents.apiDeviceProfilesOk,
      fields: {
        'stage': LogValue.token('local'),
        'durationMs': LogValue.elapsed(watch.elapsed),
      },
    );
    return local;
  } on Object catch (error) {
    AppLogger.instance.event(
      error is TimeoutException
          ? LogEvents.apiDeviceProfilesTimedOut
          : LogEvents.apiDeviceProfilesDegraded,
      fields: deviceProfileFailureFields(error, 'local'),
    );
    return null;
  }
}

/// Capability absence is a negotiated state, not a parsing failure.
void deviceProfilesUnsupported() {
  AppLogger.instance.event(
    LogEvents.apiDeviceProfilesDegraded,
    fields: {
      'stage': LogValue.token('unsupported'),
      'supported': LogValue.flag(false),
      'errorCode': LogValue.errorCode(AppErrorCode.deviceProfilesUnsupported),
    },
  );
}

void deviceProfilesDegraded(Object error, String stage) {
  AppLogger.instance.event(
    error is TimeoutException
        ? LogEvents.apiDeviceProfilesTimedOut
        : LogEvents.apiDeviceProfilesDegraded,
    fields: deviceProfileFailureFields(error, stage),
  );
}

/// A connection owns its opt-in and last confirmed value. Failed or uncertain
/// sets retry once on the next natural trigger; concurrent triggers share work.
final class DeviceProfilesClient {
  DeviceProfilesClient({
    required this.request,
    this.readLocal = readLocalDeviceProfile,
  });
  final Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)
  request;
  final Future<LocalDeviceProfile> Function() readLocal;
  bool supported = false;
  LocalDeviceProfile? local;
  String? _published;
  Future<void>? _publication;

  Future<void> negotiate(Map<String, dynamic> descriptor) async {
    supported = (descriptor['capabilities'] as List).contains(
      deviceProfilesCapability,
    );
    AppLogger.instance.event(
      LogEvents.apiDeviceProfilesObserved,
      fields: {'supported': LogValue.flag(supported)},
    );
    await _publishOwn();
  }

  Future<void> _publishOwn() =>
      _publication ??= _publishOwnOnce().whenComplete(() {
        _publication = null;
      });

  Future<void> _publishOwnOnce() async {
    local = await loadLocalDeviceProfile(readLocal);
    final value = local;
    if (!supported || value == null) return;
    final encoded = canonicalString(value.toJson());
    if (_published == encoded) return;
    AppLogger.instance.event(
      LogEvents.apiDeviceProfilesStarted,
      fields: {'stage': LogValue.token('set')},
    );
    try {
      await request('device_profile_set', value.toJson());
      _published = encoded;
      AppLogger.instance.event(
        LogEvents.apiDeviceProfilesOk,
        fields: {'stage': LogValue.token('set')},
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiDeviceProfilesTimedOut
            : LogEvents.apiDeviceProfilesDegraded,
        fields: deviceProfileFailureFields(error, 'set'),
      );
    }
  }

  Future<List<DeviceProfile>> load() async {
    AppLogger.instance.event(
      LogEvents.apiDeviceProfilesStarted,
      fields: {'stage': LogValue.token('load')},
    );
    try {
      if (!supported) {
        // Negotiation already attempts publication once for this trigger.
        await _recheckSupport();
      } else {
        await _publishOwn();
      }
      if (!supported) {
        deviceProfilesUnsupported();
        return const [];
      }
      final body = await request('device_profiles', {});
      final profiles = parseDeviceProfiles(body);
      AppLogger.instance.event(
        LogEvents.apiDeviceProfilesOk,
        fields: {
          'stage': LogValue.token('load'),
          'count': LogValue.count(profiles.length),
        },
      );
      return profiles;
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiDeviceProfilesTimedOut
            : LogEvents.apiDeviceProfilesDegraded,
        fields: deviceProfileFailureFields(error, 'load'),
      );
      return const [];
    }
  }

  Future<void> _recheckSupport() async {
    AppLogger.instance.event(
      LogEvents.apiDeviceProfilesStarted,
      fields: {
        'stage': LogValue.token('connect'),
        'operation': LogValue.token('protocol'),
      },
    );
    final descriptor = await bounded(
      request('protocol', {
        'maxVersion': 3,
        // Protocol updates the connector's other opt-ins too, so preserve
        // the full advertisement used when the gateway opens.
        'accept': [
          ...hermesRelaySupportedCapabilities.map((c) => c.wireName),
          'history_import_v1',
          'agent_credentials_v1',
          'agent_profile_v1',
          deviceProfilesCapability,
          'trusted_add_code_v1_r6',
          'membership_leave_v1',
        ],
      }),
      within: InteractionBudgets.hermesRead,
      onTimeout: LogEvents.apiDeviceProfilesTimedOut,
      // This boundary diagnoses negotiation; load owns the fallback outcome.
      reportError: (error, elapsed) => deviceProfilesDegraded(error, 'connect'),
    );
    await negotiate(descriptor);
    AppLogger.instance.event(
      LogEvents.apiDeviceProfilesOk,
      fields: {
        'stage': LogValue.token('connect'),
        'operation': LogValue.token('protocol'),
        'supported': LogValue.flag(supported),
      },
    );
  }
}

List<DeviceProfile> parseDeviceProfiles(Map<String, dynamic> body) {
  exact(body, ['devices']);
  final devices = body['devices'];
  if (devices is! List || devices.length > 32) protocolFail('invalid_shape');
  final profiles = devices
      .map((d) => DeviceProfile.fromJson(protocolMap(d)))
      .toList();
  if (profiles.map((d) => d.id).toSet().length != profiles.length) {
    protocolFail('invalid_shape');
  }
  return profiles;
}

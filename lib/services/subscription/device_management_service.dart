// SPDX-License-Identifier: MIT
import 'dart:io' show Platform;
import 'dart:async';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/config/app_config.dart';
import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../logging/failure_diagnostics.dart';
import '../../core/config/supabase_providers.dart';
import '../../core/utils/log_ref.dart';
import '../installation/installation_identity_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../sync/bounded_postgrest.dart';
import 'device_session_availability.dart';

/// Service for listing and remotely signing out authenticated devices.
///
/// Each device uses the secure installation identity, which portable and OS
/// backups never copy. Devices are tracked in the
/// `user_devices` Supabase table.
///
/// Auth session ownership is checked by server RPCs. Device IDs and names
/// are display metadata, never credentials or a source of authorization.
class DeviceManagementService {
  final SupabaseClient _supabase;
  final SyncTimeouts _timeouts;
  final InstallationIdentityService _installationIdentity;

  DeviceManagementService(
    this._supabase, {
    SyncTimeouts timeouts = const SyncTimeouts(),
    InstallationIdentityService? installationIdentity,
  }) : _timeouts = timeouts,
       _installationIdentity =
           installationIdentity ?? InstallationIdentityService.shared;

  /// Binds only the caller's live Auth session, then updates its heartbeat.
  /// The limit remains informational; old sign-ins must still be visible.
  Future<void> registerDevice() async {
    if (_supabase.auth.currentUser == null) return;
    final availability = DeviceSessionAvailability.forClient(_supabase);
    if (availability.unavailable) return;
    try {
      await bounded<void>(
        Future<void>.sync(() async {
          try {
            final deviceId = await _getDeviceId();
            await _supabase.rpc(
              'register_own_device_session',
              params: {
                'p_device_id': deviceId,
                'p_device_name': await _getDeviceName(),
                'p_platform': _getPlatform(),
              },
            );
          } catch (error) {
            if (!DeviceSessionAvailability.isMissingRpc(error)) rethrow;
            availability.markUnavailable();
          }
        }),
        onTimeout: LogEvents.subscriptionDeviceRegistrationTimedOut,
        within: _timeouts.write,
        reportError: (error, elapsed) {
          final diagnostic = FailureDiagnostic.subscription(
            error,
            signedOut: _supabase.auth.currentUser == null,
            fallbackCode: AppErrorCode.subscriptionDeviceRegistrationFailed,
          );
          AppLogger.instance.event(
            diagnostic.deviceRegistrationEvent,
            fields: {
              ...diagnostic.fields,
              'elapsedMs': LogValue.elapsed(elapsed),
            },
          );
        },
      );
    } on TimeoutException catch (error) {
      // The domain reporter above owns the deadline diagnostic.
      throw BoundedRemoteTimeout(
        eventId: LogEvents.subscriptionDeviceRegistrationTimedOut.id,
        budget: _timeouts.write,
        cause: error,
      );
    }
  }

  /// Lists live sessions, or legacy metadata when the list RPC is absent.
  /// Real read failures still reach the screen; fallback cannot revoke devices.
  Future<List<DeviceInfo>> getDevices() async {
    final user = _supabase.auth.currentUser;
    if (user == null) return [];
    final availability = DeviceSessionAvailability.forClient(_supabase);
    if (!availability.legacyListing) {
      final response = await boundedRemoteCall(
        () async {
          try {
            return await _supabase.rpc('list_own_signed_in_devices') as List;
          } catch (error) {
            if (!DeviceSessionAvailability.isMissingRpc(error)) rethrow;
            availability.legacyListing = true;
            availability.markUnavailable();
            return const [];
          }
        },
        event: LogEvents.subscriptionDeviceListTimedOut,
        within: _timeouts.read,
      );
      if (!availability.legacyListing) {
        return response
            .map(
              (json) => DeviceInfo.fromJson(
                json as Map<String, dynamic>,
                canSignOut: !availability.unavailable,
              ),
            )
            .toList();
      }
    }
    final deviceId = await _getDeviceId();
    final response = await boundedRemote(
      _supabase
          .from('user_devices')
          .select(
            'id,device_id,device_name,platform,last_active_at,first_registered_at',
          )
          .eq('user_id', user.id)
          .eq('is_active', true)
          .order('last_active_at', ascending: false),
      event: LogEvents.subscriptionDeviceListTimedOut,
      within: _timeouts.read,
    );
    return response
        .map(
          (json) => DeviceInfo.fromJson(
            json,
            isCurrentDevice: json['device_id'] == deviceId,
            canSignOut: false,
          ),
        )
        .toList();
  }

  /// Ends all live sessions bound to one of the caller's other devices.
  /// A false response is never presented as a successful sign-out.
  Future<void> deactivateDevice(String deviceId) async {
    if (_supabase.auth.currentUser == null) {
      throw StateError('Not authenticated');
    }
    final result = await boundedRemote(
      _supabase.rpc('sign_out_own_device', params: {'p_device_id': deviceId}),
      event: LogEvents.subscriptionDeviceDeactivationTimedOut,
      within: _timeouts.write,
    );
    if (result != true) {
      throw StateError('Device sign-out was not acknowledged');
    }
    AppLogger.instance.event(
      LogEvents.subscriptionDeviceDeactivationOk,
      fields: {'deviceRef': LogValue.ref(LogRef.uuid(deviceId))},
    );
  }

  /// Updates presence without allowing a revoked session to register again.
  Future<void> touchDevice() => registerDevice();

  Future<String> _getDeviceId() async =>
      (await _installationIdentity.getOrCreate()).canonicalUuid;

  /// Get a human-readable device name
  Future<String> _getDeviceName() async {
    try {
      final info = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final android = await info.androidInfo;
        return '${android.brand} ${android.model}';
      } else if (Platform.isWindows) {
        final windows = await info.windowsInfo;
        return windows.computerName;
      } else if (Platform.isIOS) {
        final ios = await info.iosInfo;
        return ios.name;
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.subscriptionDeviceNameTrace,
        error: error,
        stackTrace: stackTrace,
      );
      // device_info plugin can fail on unusual platforms; fall through.
    }
    return Platform.operatingSystem;
  }

  /// Get the platform string.
  ///
  /// Shares [ClientPlatform] with the `x-unbound-platform` request header, so
  /// a device's recorded platform and its asserted platform can never drift
  /// apart. `'unknown'` stays the row value for platforms outside the
  /// vocabulary — unlike the header, this column is always written.
  String _getPlatform() => ClientPlatform.current ?? 'unknown';
}

/// Info about a registered device
class DeviceInfo {
  final String id;
  final String deviceId;
  final String? deviceName;
  final String platform;
  final DateTime? lastActiveAt;
  final DateTime? firstRegisteredAt;
  final bool isCurrentDevice;

  /// False when caller binding or backend remote sign-out is unavailable.
  final bool canSignOut;

  const DeviceInfo({
    required this.id,
    required this.deviceId,
    this.deviceName,
    required this.platform,
    this.lastActiveAt,
    this.firstRegisteredAt,
    this.isCurrentDevice = false,
    this.canSignOut = true,
  });

  factory DeviceInfo.fromJson(
    Map<String, dynamic> json, {
    bool isCurrentDevice = false,
    bool canSignOut = true,
  }) {
    return DeviceInfo(
      id: json['id'] as String,
      deviceId: json['device_id'] as String,
      deviceName: json['device_name'] as String?,
      platform: json['platform'] as String? ?? 'unknown',
      lastActiveAt: json['last_active_at'] != null
          ? DateTime.parse(json['last_active_at'] as String)
          : null,
      firstRegisteredAt: json['first_registered_at'] != null
          ? DateTime.parse(json['first_registered_at'] as String)
          : null,
      isCurrentDevice: json['is_current_device'] as bool? ?? isCurrentDevice,
      canSignOut: canSignOut,
    );
  }
}

/// Provider for DeviceManagementService
final deviceManagementServiceProvider = Provider<DeviceManagementService>((
  ref,
) {
  final supabase = backendClient();
  return DeviceManagementService(supabase);
});

/// Provider for the current user's device list
final userDevicesProvider = FutureProvider<List<DeviceInfo>>((ref) async {
  if (ref.watch(supabaseReadyProvider)) {
    ref.watch(supabaseAuthStateProvider);
  }
  final service = ref.watch(deviceManagementServiceProvider);
  // Loading this screen must bind the caller before its sign-out controls
  // become usable; the startup heartbeat may still be in flight.
  try {
    await service.registerDevice();
  } catch (error) {
    final diagnostic = FailureDiagnostic.subscription(
      error,
      fallbackCode: AppErrorCode.subscriptionDeviceRegistrationFailed,
    );
    AppLogger.instance.event(
      diagnostic.deviceRegistrationEvent,
      fields: diagnostic.fields,
      error: error,
    );
    final devices = await service.getDevices();
    return [
      for (final device in devices)
        DeviceInfo(
          id: device.id,
          deviceId: device.deviceId,
          deviceName: device.deviceName,
          platform: device.platform,
          lastActiveAt: device.lastActiveAt,
          firstRegisteredAt: device.firstRegisteredAt,
          isCurrentDevice: device.isCurrentDevice,
          canSignOut: false,
        ),
    ];
  }
  return service.getDevices();
});

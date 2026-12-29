// SPDX-License-Identifier: MIT
import '../e2e/device_profiles.dart';

/// The existing gateway's serialized membership and offer request boundary.
/// Tests may replace transport while retaining the production device manager.
abstract interface class HermesE2eDevicePort {
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  );
  Future<Map<String, dynamic>> pairOffer(
    String actionId, {
    Map<String, dynamic>? codeRequest,
  });
}

abstract interface class HermesE2eDeviceProfilesPort {
  Future<List<DeviceProfile>> loadDeviceProfiles();
}

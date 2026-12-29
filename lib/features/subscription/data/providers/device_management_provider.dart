// SPDX-License-Identifier: MIT
import '../../../../services/subscription/device_management_service.dart'
    as device_management;

export '../../../../services/subscription/device_management_service.dart'
    show DeviceInfo;

/// Feature-local access points for the subscription device list.
final deviceManagementServiceProvider =
    device_management.deviceManagementServiceProvider;
final userDevicesProvider = device_management.userDevicesProvider;

// SPDX-License-Identifier: MIT
part of 'analytics_service.dart';

// Device context is collected separately from consent and remote log transport.
extension _AnalyticsDeviceContext on AnalyticsService {
  /// Collect device information
  Future<void> _collectDeviceInfo() async {
    try {
      final deviceInfo = DeviceInfoPlugin();

      if (Platform.isAndroid) {
        final info = await deviceInfo.androidInfo;
        _deviceModel = '${info.brand} ${info.model}';
        _osVersion =
            'Android ${info.version.release} (SDK ${info.version.sdkInt})';
      } else if (Platform.isIOS) {
        final info = await deviceInfo.iosInfo;
        _deviceModel = info.model;
        _osVersion = '${info.systemName} ${info.systemVersion}';
      } else if (Platform.isWindows) {
        final info = await deviceInfo.windowsInfo;
        _deviceModel = info.productName;
        _osVersion = 'Windows ${info.displayVersion}';
      } else if (Platform.isMacOS) {
        final info = await deviceInfo.macOsInfo;
        _deviceModel = info.model;
        _osVersion = 'macOS ${info.osRelease}';
      } else if (Platform.isLinux) {
        final info = await deviceInfo.linuxInfo;
        _deviceModel = info.prettyName;
        _osVersion = info.versionId ?? 'Unknown';
      }

      // Get app version
      try {
        final packageInfo = await PackageInfo.fromPlatform();
        _appVersion = '${packageInfo.version}+${packageInfo.buildNumber}';
      } catch (e) {
        // package_info plugin can fail on early init / unusual platforms.
        AppLogger.instance.event(
          LogEvents.analyticsDeviceInfoDegraded,
          fields: {
            'phase': LogValue.token('package_version'),
            'fallback': LogValue.token('unknown'),
          },
          error: e,
          localErrorDetail: true,
        );
        _appVersion = 'Unknown';
      }
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.analyticsDeviceInfoDegraded,
        fields: {'phase': LogValue.token('collect')},
        error: e,
        localErrorDetail: true,
      );
    }
  }
}

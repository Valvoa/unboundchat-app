// SPDX-License-Identifier: MIT
import '../../core/config/backend_build_profile.dart';
import 'hermes_webpush_credential.dart';

enum HermesPushProvider {
  fcm('fcm'),
  apns('apns'),
  unifiedPush('unifiedpush');

  const HermesPushProvider(this.wireName);

  final String wireName;
}

/// Platform push provider and opaque token registered for one relay device.
final class HermesPushToken {
  const HermesPushToken(
    this.provider,
    this.value, {
    this.environment,
    this.topic,
  });

  final HermesPushProvider provider;
  final String value;
  final String? environment;
  final String? topic;

  /// Legacy APNs pairs stay explicitly context-unknown; partial context refuses.
  void validate() {
    if (provider == HermesPushProvider.unifiedPush) {
      if (environment != null || topic != null) {
        throw ArgumentError('UnifiedPush cannot carry Apple context');
      }
      validateHermesWebPushCredential(value);
      return;
    }
    if (provider == HermesPushProvider.fcm) {
      if (environment != null || topic != null) {
        throw ArgumentError('FCM registration cannot carry Apple context');
      }
      return;
    }
    if (!RegExp(r'^[0-9a-fA-F]{16,4096}$').hasMatch(value) ||
        value.length.isOdd ||
        ((environment == null) != (topic == null)) ||
        (environment != null &&
            environment != 'sandbox' &&
            environment != 'production') ||
        (topic != null &&
            topic != BackendBuildProfile.selected.appleBundleId)) {
      throw ArgumentError('Invalid APNs registration context');
    }
  }
}

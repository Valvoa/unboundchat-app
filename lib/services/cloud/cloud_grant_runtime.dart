// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/network/http_client_factory.dart';
import '../../core/config/backend_build_profile.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../e2e/device_key_store.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../notifications/server_alert_settings.dart';
import '../notifications/server_alert_background.dart';
import 'cloud_grant_client.dart';
import 'cloud_grant_configuration.dart';
import 'cloud_grant_headers.dart';
import 'cloud_grant_session.dart';
import 'service_grant.dart';

Map<String, String> configuredCloudGrantKeys() {
  processCloudGrantConfiguration.observe();
  return processCloudGrantConfiguration.keys;
}

/// Bootstrap and headless transports can only read the selected partition's
/// existing grant. They never create authority or contact the grants service.
Future<String?> readCachedCloudGrant() async {
  final keys = configuredCloudGrantKeys();
  if (keys.isEmpty) return null;
  try {
    const storage = DeviceKeyStore.platformStorage;
    const currentKey =
        'unboundchat.current_local_data_authenticated_user_id_v1';
    final account = await storage.read(key: currentKey);
    final identity = account == null
        ? const LocalDataIdentity.guest()
        : LocalDataIdentity.authenticated(account);
    final token = await CloudGrantCache(
      key: 'unboundchat.${identity.namespace ?? 'guest'}.cloud_grant_v1',
    ).read();
    if (token == null) return null;
    final device = await DeviceKeyStore.reader(identity: identity).publicKeys();
    await CloudGrantVerifier(keys: keys).verifyForDisplay(
      token,
      deviceKey: cloudBase64(device.signingKey.bytes),
      now: DateTime.now(),
    );
    return await storage.read(key: currentKey) == account ? token : null;
  } on Object catch (error) {
    AppLogger.instance.event(
      LogEvents.subscriptionCloudRefreshDegraded,
      fields: {
        'reason': LogValue.token('cached_header'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
      },
    );
    return null;
  }
}

/// Foreground owners share the same per-partition secure cache contract. A
/// verified account session enrolls each device into its existing service pool.
final class CloudGrantRuntime {
  CloudGrantRuntime({
    HttpClientFactory httpClientFactory = createHttpClient,
    required LocalDataIdentity identity,
    required void Function() requireCurrent,
    Map<String, String>? keys,
    CloudGrantConfiguration? configuration,
    DioCloudGrantTransport Function(Uri endpoint)? transportFactory,
  }) {
    assert(keys == null || configuration == null);
    final config =
        configuration ??
        (keys == null
            ? processCloudGrantConfiguration
            : CloudGrantConfiguration.fromKeys(keys));
    config.observe();
    final trustedKeys = config.keys;
    final store = DeviceKeyStore(
      identity: identity,
      requireCurrent: requireCurrent,
    );
    final signer = E2eCloudDeviceSigner(store, initialize: true);
    final alerts = ServerAlertSettings(identity: identity);
    session = CloudGrantSession(
      acquisitionEnabled: config.canAcquire && identity.isAuthenticated,
      fetch: () async {
        requireCurrent();
        if (!BackendBuildProfile.selected.isConfigured) {
          throw StateError('Cloud backend configuration unavailable');
        }
        final endpoint = Uri.parse(
          '${BackendBuildProfile.selected.supabaseUrl}/functions/v1/cloud-grants',
        );
        _transport ??=
            transportFactory?.call(endpoint) ??
            DioCloudGrantTransport(
              httpClientFactory: httpClientFactory,
              endpoint: endpoint,
              accessToken: () {
                requireCurrent();
                final session = Supabase.instance.client.auth.currentSession;
                if (session == null || session.user.id != identity.userId) {
                  throw StateError('Cloud account session unavailable');
                }
                return session.accessToken;
              },
            );
        final response = await CloudGrantClient(
          transport: _transport!,
          signer: signer,
        ).execute(CloudOperation.enroll);
        requireCurrent();
        return response['grant'] as String;
      },
      deviceKey: signer.publicKey,
      verifier: CloudGrantVerifier(keys: trustedKeys),
      cache: CloudGrantCache(
        key: 'unboundchat.${identity.namespace ?? 'guest'}.cloud_grant_v1',
      ),
      onPlanChanged: (state) async {
        requireCurrent();
        await alerts.setPaid(state.alertsAllowed);
      },
    );
    _lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        session.setActive(state == AppLifecycleState.resumed);
        if (state == AppLifecycleState.resumed) {
          unawaited(drainServerAlertBackgroundOutcomes());
        }
      },
    );
    unawaited(session.initialize());
    unawaited(drainServerAlertBackgroundOutcomes());
  }
  late final CloudGrantSession session;
  late final AppLifecycleListener _lifecycle;
  DioCloudGrantTransport? _transport;
  String? token() => session.headers()[cloudServiceGrantHeader];
  void dispose() {
    session.dispose();
    _lifecycle.dispose();
    _transport?.close();
  }
}

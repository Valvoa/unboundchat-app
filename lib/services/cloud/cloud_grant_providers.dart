// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/network/http_client_factory.dart';
import '../../core/config/backend_build_profile.dart';
import '../../core/local_data/local_data_identity.dart';
import '../e2e/device_key_store.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'cloud_grant_client.dart';
import 'cloud_grant_configuration.dart';
import 'cloud_family_repository.dart';
import 'cloud_grant_session.dart';
import 'cloud_grant_runtime.dart';

final cloudGrantConfigurationProvider = Provider<CloudGrantConfiguration>((
  ref,
) {
  return processCloudGrantConfiguration;
});

/// Public signing keys are deployment inputs, never learned from a grant.
final cloudGrantPublicKeysProvider = Provider<Map<String, String>>((ref) {
  final config = ref.watch(cloudGrantConfigurationProvider);
  config.observe();
  return config.keys;
});

final cloudGrantClientProvider = Provider<CloudGrantClient>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final profile = BackendBuildProfile.selected;
  final transport = DioCloudGrantTransport(
    httpClientFactory: ref.watch(httpClientFactoryProvider),
    endpoint: Uri.parse('${profile.supabaseUrl}/functions/v1/cloud-grants'),
  );
  ref.onDispose(transport.close);
  final store = DeviceKeyStore(
    identity: identity,
    requireCurrent: () {
      if (!ref.mounted ||
          ref.read(localDataIdentityProvider) != identity ||
          ref.read(localDataPartitionAccessProvider) !=
              LocalDataPartitionAccess.ready) {
        throw StateError('Cloud local owner unavailable');
      }
    },
  );
  return CloudGrantClient(
    transport: transport,
    signer: E2eCloudDeviceSigner(store, initialize: true),
  );
});

final cloudGrantSessionProvider = Provider<CloudGrantSession>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final configuration = ref.watch(cloudGrantConfigurationProvider);
  final runtime = CloudGrantRuntime(
    httpClientFactory: ref.watch(httpClientFactoryProvider),
    identity: identity,
    configuration: configuration,
    requireCurrent: () {
      if (!ref.mounted ||
          ref.read(localDataIdentityProvider) != identity ||
          ref.read(localDataPartitionAccessProvider) !=
              LocalDataPartitionAccess.ready) {
        throw StateError('Cloud local owner unavailable');
      }
    },
  );
  ref.onDispose(runtime.dispose);
  return runtime.session;
});

final cloudPlanProvider = StreamProvider<CloudPlanState>((ref) {
  final session = ref.watch(cloudGrantSessionProvider);
  return Stream.multi((controller) {
    final subscription = session.changes.listen(
      controller.addSync,
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          LogEvents.subscriptionCloudRefreshDegraded,
          fields: {
            'reason': LogValue.token('plan_stream'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
        );
        controller.addErrorSync(error, stack);
      },
      onDone: controller.closeSync,
    );
    controller.addSync(session.current);
    controller.onCancel = subscription.cancel;
  });
});

final cloudFamilyRepositoryProvider = Provider<CloudFamilyRepository>((ref) {
  return CloudFamilyRepository(
    ref.watch(cloudGrantClientProvider),
    onChanged: () => ref.read(cloudGrantSessionProvider).refresh(),
  );
});

final cloudFamilyRosterProvider = FutureProvider<CloudFamilyRoster>((ref) {
  return ref.watch(cloudFamilyRepositoryProvider).listMembersAndDevices();
});

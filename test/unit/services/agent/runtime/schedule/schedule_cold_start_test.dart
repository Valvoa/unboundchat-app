// SPDX-License-Identifier: MIT
import 'package:drift/native.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/foundation.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_platform.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/workspace/data/workspace_providers.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_engine.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_headless.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_headless_context.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_provider.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../../../helpers/fake_workspace_file_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final signedIn in [false, true]) {
    test(
      'real headless graph and scan need no Supabase client; signedIn=$signedIn',
      () async {
        SharedPreferences.setMockInitialValues({});
        final identity = signedIn
            ? LocalDataIdentity.authenticated('fixture-account')
            : const LocalDataIdentity.guest();
        FlutterSecureStorage.setMockInitialValues({
          if (signedIn)
            'unboundchat.current_local_data_authenticated_user_id_v1':
                identity.userId!,
        });
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SchedulePlatform.channel, (call) async {
              if (call.method == 'timeZone') return 'UTC';
              return null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(SchedulePlatform.channel, null),
        );
        final db = AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: identity,
        );
        final container = createAgentScheduleHeadlessContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            runtimeScheduleTargetPlatformProvider.overrideWithValue(
              TargetPlatform.android,
            ),
            freeTierAdmissionProvider.overrideWith((ref) async => null),
            syncEncryptionProvider.overrideWith(() => SyncEncryptionService()),
            workspaceFileStoreProvider.overrideWith(
              (ref) async => FakeWorkspaceFileStore(),
            ),
            runtimeScheduleMigrationProvider.overrideWith((ref) async {}),
          ],
        );
        addTearDown(() async {
          container.dispose();
          await db.close();
        });
        await runAgentScheduleHeadless(
          container,
          trigger: ScheduleRunTrigger.androidWorker,
        );
        final engine = await container.read(
          runtimeScheduleGraphProvider.future,
        );
        expect(engine, isA<DriftScheduleEngine>());
        expect(container.read(localDataIdentityProvider), identity);
        expect(container.exists(localDataPartitionControllerProvider), false);
        expect(container.exists(syncAuthProvider), false);
        expect(container.exists(syncServiceProvider), false);
        expect(container.exists(supabaseClientProvider), false);
        await engine.stop();
      },
    );
  }
}

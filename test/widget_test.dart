// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:unboundchat/app.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_provider.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

void main() {
  testWidgets(
    'sync status does not start the engine before Supabase is ready',
    (tester) async {
      var engineReads = 0;
      final container = ProviderContainer(
        overrides: [
          supabaseReadyProvider.overrideWithValue(false),
          // Offline re-probe now owns native polling for every live observer.
          // This test exercises sync admission, independently of that monitor.
          connectivityStreamProvider.overrideWith(
            (_) => Stream.value(NetworkStatus.online),
          ),
          syncServiceProvider.overrideWith((ref) {
            engineReads++;
            throw StateError('Sync engine must not start without Supabase');
          }),
          pendingSyncCountProvider.overrideWithValue(const AsyncData(0)),
        ],
      );
      addTearDown(container.dispose);
      container.listen(syncPresentationStatusProvider, (_, _) {});
      container.listen(syncEngineActivityProvider, (_, _) {});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1));

      expect(
        container.read(syncStatusProvider).requireValue.state,
        SyncState.disabled,
      );
      expect(container.read(syncEngineActivityProvider).requireValue, isFalse);
      expect(
        container.read(syncPresentationStatusProvider).requireValue.state,
        SyncState.disabled,
      );
      expect(engineReads, 0);
    },
  );

  for (final lateRead in [false, true]) {
    testWidgets('startup cleanup ends with the app; late read: $lateRead', (
      tester,
    ) async {
      final persistence = _HeldConsentPersistence();
      final store = AiTransferConsentStore(persistence);
      final container = ProviderContainer(
        overrides: [
          aiTransferConsentStoreProvider.overrideWithValue(store),
          // Offline re-probe has a separate owner from consent cleanup. Keep
          // native polling out of this externally owned test container.
          connectivityStreamProvider.overrideWith(
            (_) => Stream.value(NetworkStatus.online),
          ),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(container: container, child: const ChatApp()),
      );
      await tester.pump();
      expect(persistence.reads, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(store.available(const LocalDataIdentity.guest()), isTrue);
      if (lateRead) {
        final legacy = AiTransferConsentScope(
          destination: 'hermes:retired',
          purpose: AiTransferPurpose.chat,
          data: {AiTransferData.text},
          disclosureRevision: 1,
          configurationGeneration: 'old',
        );
        persistence.readResult.complete(
          jsonEncode({
            'version': 3,
            'grants': [
              {'scope': legacy.toJson(), 'instanceId': 'a' * 64},
            ],
          }),
        );
        await tester.pump();
      }
      expect(persistence.writes, 0);
      // Flutter's normal pending-timer check also runs with the native read held.
    });
  }

  testWidgets('ChatApp widget can be instantiated', (tester) async {
    // This is a smoke test - verifies the app widget can be created
    // without throwing an exception during build.
    //
    // Note: Full widget testing would require mocking:
    // - Database (Drift)
    // - SecureStorage
    // - SharedPreferences
    // - Platform channels (for speech, TTS, etc.)

    await tester.pumpWidget(const ProviderScope(child: ChatApp()));

    // The app should render something (even if services aren't initialized)
    // We just verify no exception was thrown during initial build
    expect(find.byType(MaterialApp), findsOneWidget);
  });

  testWidgets('ChatApp uses Material 3 design', (tester) async {
    await tester.pumpWidget(const ProviderScope(child: ChatApp()));

    // Verify MaterialApp is present and configured
    final materialApp = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(materialApp.title, equals('UnboundChat'));
    expect(materialApp.debugShowCheckedModeBanner, isFalse);
  });
}

class _HeldConsentPersistence implements AiTransferConsentPersistence {
  final readResult = Completer<String?>();
  int reads = 0;
  int writes = 0;
  @override
  Future<String?> read(String key) {
    reads++;
    return readResult.future;
  }

  @override
  Future<void> write(String key, String value) async {
    writes++;
  }

  @override
  Future<void> delete(String key) async {
    writes++;
  }
}

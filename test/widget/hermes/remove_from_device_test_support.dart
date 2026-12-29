// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/e2e/data/history_import_provider.dart';
import 'package:unboundchat/features/hermes/hermes_management_controller.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart'
    show HermesRelayManagementGateway;
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

import '../../helpers/history_import_fake.dart';
import '../e2e/migration_removal_test_support.dart';

/// The relay lists this Simple agent; [removeGhost] is saved but no longer
/// listed. Both come from the shared migration doubles.
const removeAlpha = migrationSource;
const removeGhost = otherSimple;
const removeOwner = 'account-one';

/// The labels Settings gives the two saved agents side by side.
const removeAlphaLabel = 'Hermes · …b0000000-0000-4000-8000-000000000000';
const removeGhostLabel = 'Hermes · …a0000000-0000-4000-8000-000000000000';

String removeMarkKey() =>
    'local_data_account_v1.'
    '${LocalDataIdentity.authenticated(removeOwner).namespace}.'
    'hermes_removed_gateways_v1';

/// The shared relay double, with the ghost already gone from its list.
MigrationRemote removeRemote() => MigrationRemote()..revoked.add(removeGhost);

final class _Timer implements Timer {
  @override
  void cancel() {}

  @override
  bool get isActive => false;

  @override
  int get tick => 0;
}

/// SharedPreferences that refuse every write.
final class RefusingPreferences implements SharedPreferences {
  @override
  Object? get(String key) => null;

  @override
  String? getString(String key) => null;

  @override
  bool? getBool(String key) => null;

  @override
  bool containsKey(String key) => false;

  @override
  List<String>? getStringList(String key) => null;

  @override
  Future<bool> setStringList(String key, List<String> value) async => false;

  @override
  Future<bool> remove(String key) async => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Settings → Agents with both saved Simple agents.
List<Override> removeFromDeviceOverrides(
  MigrationRemote remote, {
  Completer<void>? routesHold,
  SharedPreferences? preferences,
}) {
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  return [
    databaseProvider.overrideWithValue(db),
    chatEngineCatalogProvider.overrideWith(
      (_) => Stream.value(const ChatEngineCatalog(agents: [])),
    ),
    visibleConversationListViewProvider.overrideWithValue(const AsyncData([])),
    addCodeAvailabilityProvider.overrideWith((ref, binding) async => false),
    agentReachabilityProbeProvider.overrideWithValue((_) async {}),
    hermesE2eGatewaysProvider.overrideWith((_) async {
      await routesHold?.future;
      return const <String, dynamic>{};
    }),
    e2ePushRegistrationProvider.overrideWithValue(null),
    cachedAgentProfilesProvider.overrideWithValue(const {}),
    hermesHistoryImportPortProvider.overrideWithValue(FakeHistory()),
    hermesManagementAccessProvider.overrideWithValue(
      HermesManagementAccess.ready,
    ),
    hermesManagementRemoteRepositoryProvider.overrideWithValue(remote),
    hermesManagementCacheRepositoryProvider.overrideWithValue(MigrationCache()),
    hermesManagementRelayBaseUriProvider.overrideWithValue(
      Uri.parse('https://relay.example.test/api'),
    ),
    hermesManagementNowProvider.overrideWithValue(
      () => DateTime.utc(2026, 9, 7, 12),
    ),
    hermesManagementTimerFactoryProvider.overrideWithValue(
      (duration, callback) => _Timer(),
    ),
    if (preferences != null)
      localDataSharedPreferencesProvider(
        LocalDataIdentity.authenticated(removeOwner),
      ).overrideWithValue(Future.value(preferences)),
  ];
}

ProviderContainer removeContainer(Element element) =>
    ProviderScope.containerOf(element, listen: false);

/// The person is signed in to [removeOwner]'s partition.
void signInForRemove(ProviderContainer container) => container
    .read(localDataIdentityProvider.notifier)
    .setForTesting(LocalDataIdentity.authenticated(removeOwner));

/// The Settings list applied: it names [removeAlpha] only, disconnected.
void applyRemoveList(ProviderContainer container) {
  container.read(hermesRelayObservationProvider.notifier).markManagementListed({
    removeAlpha,
  });
}

/// The relay reports [removeAlpha] connected.
void connectRemoveAlpha(ProviderContainer container) =>
    container.read(hermesDiscoveredGatewaysProvider.notifier).state = [
      HermesRelayManagementGateway(
        gatewayId: removeAlpha,
        connected: true,
        createdAt: DateTime.utc(2026, 10, 30),
      ),
    ];

/// Finder root for the screen under test.
final removeScreen = find.byType(HermesManagementScreen);

/// Scrolls the Settings list until [target] is built and visible.
Future<void> revealInSettings(WidgetTester tester, Finder target) async {
  await tester.scrollUntilVisible(
    target,
    200,
    scrollable: find
        .descendant(
          of: find.byKey(const ValueKey('hermes-management-scroll')),
          matching: find.byType(Scrollable),
        )
        .first,
  );
  await tester.pump();
}

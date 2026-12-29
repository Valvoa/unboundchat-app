// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/e2e/agent_profile.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

const _binding = 'gw-byoc-0123456789abcdef0123456789abcdef';
const _legacy = 'gw-legacy1234567890';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final snapshot in [
    'active',
    'deleted',
    'empty_page',
    'empty_then_ready',
    'unavailable',
  ]) {
    test(
      'verified Encrypted agent starts its first chat after mailbox drain: $snapshot',
      () async {
        SharedPreferences.setMockInitialValues({});
        final f = await runtimeTestFixture(binding: _binding);
        const storage = FlutterSecureStorage();
        const registryKey = 'unboundchat.guest.e2e_gateways_v1';
        final routes =
            jsonDecode((await storage.read(key: registryKey))!)
                as Map<String, dynamic>;
        routes[_binding]['legacySource'] = _legacy;
        routes[_binding]['agentProfile'] = AgentProfile.hermesDefaults.toJson();
        await storage.write(key: registryKey, value: jsonEncode(routes));
        SecureStorageReadCache.clearAll();
        final store = HermesE2eGatewayStore(
          identity: const LocalDataIdentity.guest(),
          requireCurrent: () {},
        );
        await expectLater(
          store.requireLegacy(_legacy),
          throwsA(isA<HermesLegacyRouteBlocked>()),
        );
        final scope = ProviderContainer(
          overrides: [
            hermesMessengerRepositoryProvider.overrideWithValue(
              f.runtime.repository,
            ),
            hermesE2eRuntimeProvider.overrideWith((_) async => f.runtime),
            e2eUsableGatewayIdsProvider.overrideWithValue({_binding}),
            conversationListActionsProvider.overrideWithValue(
              ConversationListActions(
                ConversationListProjection(f.db),
                f.runtime.repository,
                (_) async {},
              ),
            ),
          ],
        );
        addTearDown(scope.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        addTearDown(() async {
          await f.runtime.close();
          await f.runtime.repository.settleIconAssignments();
          await f.db.close();
        });
        await f.runtime.repository.bindChannel(
          gatewayId: _legacy,
          localDeviceId: 'legacy-device',
          channelId: 'legacy-channel',
          displayName: 'Legacy',
        );
        if (snapshot == 'deleted') {
          f.mailbox.conversationDescriptors = [
            {
              ...mailboxDescriptor(mailboxRoot),
              'gatewayId': _binding,
              'lifecycle': 'deleted',
              'title': null,
            },
          ];
        }
        if (snapshot == 'empty_then_ready' || snapshot == 'unavailable') {
          f.mailbox.conversationDescriptors = [];
        }
        await f.runtime.start(await store.gateways());
        expect(
          logs,
          contains(
            allOf(
              contains('reason=verified_profile_observed'),
              contains('count=0'),
            ),
          ),
        );
        if (snapshot == 'empty_page') {
          await f.mailbox.reply('conversations_result', {
            'protocolVersion': 3,
            'deviceGeneration': mailboxGeneration,
            'capabilityRevision': 1,
            'topologyRevision': 1,
            'conversations': <Object?>[],
            'nextAfter': null,
          });
          await f.runtime.tick();
        }
        if (snapshot == 'unavailable') {
          await expectLater(
            scope.read(agentConversationStarterProvider)(
              const HermesEngine(gatewayId: _binding),
              'PRIVATE-FIRST-CHAT',
            ),
            throwsStateError,
          );
          expect(f.mailbox.conversationReads, 2);
          expect(
            logs,
            contains(
              allOf(
                contains('event=api.hermes_root_bootstrap.failed'),
                contains('reason=conversation_threads_unavailable'),
                contains('errorCode=agent_chat_creation_failed'),
                contains('errorRuntimeType=StateError'),
              ),
            ),
          );
          expect(f.mailbox.sentText, isNull);
          expect(logs.join(), isNot(contains('PRIVATE-FIRST-CHAT')));
          return;
        }
        f.mailbox.conversationDescriptors = null;
        final created = await scope.read(agentConversationStarterProvider)(
          const HermesEngine(gatewayId: _binding),
          'PRIVATE-FIRST-CHAT',
        );
        final address = await f.runtime.repository.loadConversationAddress(
          created,
        );
        expect(address.value!.gatewayId, _binding);
        expect(address.value!.rootChannelId, mailboxRoot);
        expect(address.value!.remoteConversationId, isNot(mailboxRoot));
        if (snapshot == 'empty_then_ready') {
          expect(f.mailbox.conversationReads, 2);
          expect(
            logs,
            contains(contains('event=api.hermes_root_bootstrap.ok')),
          );
        }
        await f.runtime.tick();
        expect(f.mailbox.sentText, 'PRIVATE-FIRST-CHAT');
        expect(logs.join(), isNot(contains('PRIVATE-FIRST-CHAT')));
      },
    );
  }

  for (final replacement in ['complete', 'generation', 'capability']) {
    test('root admission does not survive $replacement replacement', () async {
      SharedPreferences.setMockInitialValues({});
      final f = await runtimeTestFixture(binding: _binding);
      addTearDown(() async {
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      });
      final store = HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      );
      await f.runtime.start(await store.gateways());
      expect(f.runtime.repository.hasUsableConversationRoot(_binding), isTrue);
      f.runtime.repository.setConversationAdmission(
        _binding,
        HermesConversationGatewayAdmission(
          deviceGeneration: replacement == 'generation'
              ? 'new-generation'
              : mailboxGeneration,
          capabilityRevision: replacement == 'capability' ? 2 : 1,
          rootChannelIds: [],
        ),
        complete: replacement == 'complete',
      );
      expect(f.runtime.repository.hasUsableConversationRoot(_binding), isFalse);
      final draft = await f.runtime.repository.createConversationDraft(
        _binding,
      );
      expect(draft.code, 'conversation_threads_unavailable');
      expect(draft.value, isNull);
    });
  }
}

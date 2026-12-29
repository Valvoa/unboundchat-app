// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

import '../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;

  setUp(() {
    db = createTestDatabase();
    repository = DriftHermesMessengerRepository(db);
  });

  tearDown(() => db.close());

  test(
    'child-first topology resolves reactively and keeps the remote link',
    () async {
      final emissions = <HermesCachedManagementTopology>[];
      final subscription = repository.watchManagementTopology().listen(
        emissions.add,
      );
      addTearDown(subscription.cancel);

      await repository.applyTopologySnapshot(
        _snapshot([
          _child('child', parent: 'root'),
          _root('root', archived: true),
        ]),
      );
      await _eventually(
        () => emissions.any((value) => value.gateways.isNotEmpty),
      );
      final topology = emissions.last;
      final child = _cachedChannel(topology, 'gateway-1', 'child');
      final parent = _cachedChannel(topology, 'gateway-1', 'root');
      expect(child.parent.kind, HermesCachedManagementParentKind.child);
      expect(child.parent.remoteChannelId, 'root');
      expect(child.parent.localConversationId, parent.localConversationId);
      expect(parent.availability, HermesManagementChannelAvailability.archived);

      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: child.localConversationId!,
              content: 'child transcript survives',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
            ),
          );
      await (db.update(db.conversations)..where(
            (conversation) =>
                conversation.id.equals(parent.localConversationId!),
          ))
          .write(const ConversationsCompanion(isDeleted: Value(true)));
      await _eventually(() {
        if (emissions.isEmpty) return false;
        return _cachedChannel(
              emissions.last,
              'gateway-1',
              'child',
            ).parent.localConversationId ==
            null;
      });

      final storedChild = (await db.select(db.hermesChannelBindings).get())
          .singleWhere((binding) => binding.channelId == 'child');
      expect(storedChild.remoteParentKnown, isTrue);
      expect(storedChild.remoteParentChannelId, 'root');
      expect(
        (await (db.select(db.messages)..where(
                  (message) =>
                      message.conversationId.equals(child.localConversationId!),
                ))
                .getSingle())
            .content,
        'child transcript survives',
      );
    },
  );

  test('a topology snapshot replaces a diverged local title', () async {
    await repository.applyTopologySnapshot(
      _snapshot([_root('channel', displayName: 'Remote old')]),
    );
    final conversationId =
        (await db.select(db.hermesChannelBindings).getSingle()).conversationId;
    await repository.renameConversationLocally(conversationId, 'My local name');

    await repository.applyTopologySnapshot(
      _snapshot([_root('channel', displayName: 'Remote new')]),
    );

    final conversation = await (db.select(
      db.conversations,
    )..where((table) => table.id.equals(conversationId))).getSingle();
    // The relay name is the single source of truth: a local-only title must
    // not stick, or every later remote rename is silently ignored.
    expect(conversation.title, 'Remote new');
    expect(conversation.pendingSync, isFalse);
    expect(
      (await db.select(db.hermesChannelBindings).getSingle()).displayName,
      'Remote new',
    );
  });

  test('a deleted conversation keeps its title through a snapshot', () async {
    await repository.applyTopologySnapshot(
      _snapshot([_root('channel', displayName: 'Remote old')]),
    );
    final conversationId =
        (await db.select(db.hermesChannelBindings).getSingle()).conversationId;
    await repository.deleteConversationLocally(conversationId);

    await repository.applyTopologySnapshot(
      _snapshot([_root('channel', displayName: 'Remote new')]),
    );

    final conversation = await (db.select(
      db.conversations,
    )..where((table) => table.id.equals(conversationId))).getSingle();
    expect(conversation.isDeleted, isTrue);
    expect(conversation.title, 'Remote old');
    expect(
      (await db.select(db.hermesChannelBindings).getSingle()).displayName,
      'Remote new',
    );
  });

  test(
    'base refresh preserves knowledge and immutable conflicts roll back',
    () async {
      await repository.applyTopologySnapshot(
        _snapshot([_root('root'), _child('child', parent: 'root')]),
      );
      await repository.applyTopologySnapshot(
        _snapshot([
          const HermesTopologyChannel(
            channelId: 'child',
            displayName: 'Base child',
            archived: true,
          ),
        ]),
      );
      var child = (await db.select(db.hermesChannelBindings).get()).singleWhere(
        (binding) => binding.channelId == 'child',
      );
      expect(
        (child.remoteParentKnown, child.remoteParentChannelId),
        (true, 'root'),
      );
      expect(child.availability, HermesChannelAvailability.archived);

      await expectLater(
        repository.applyTopologySnapshot(
          _snapshot([
            _root('root', displayName: 'Changed root'),
            _root('child', displayName: 'Changed child'),
          ]),
        ),
        throwsA(
          isA<HermesMessengerException>().having(
            (error) => error.reason,
            'reason',
            HermesMessengerFailure.inconsistentRemoteEvent,
          ),
        ),
      );
      child = (await db.select(db.hermesChannelBindings).get()).singleWhere(
        (binding) => binding.channelId == 'child',
      );
      expect(child.displayName, 'Base child');
      expect(child.availability, HermesChannelAvailability.archived);
      expect(child.remoteParentChannelId, 'root');

      await expectLater(
        repository.applyTopologySnapshot(
          _snapshot([
            _root('root'),
            _root('other-root'),
            _child('child', parent: 'other-root'),
          ]),
        ),
        throwsA(isA<HermesMessengerException>()),
      );
      child = (await db.select(db.hermesChannelBindings).get()).singleWhere(
        (binding) => binding.channelId == 'child',
      );
      expect(child.remoteParentChannelId, 'root');
    },
  );

  test(
    'first qualified observation establishes root or child exactly once',
    () async {
      await repository.applyTopologySnapshot(
        _snapshot([
          const HermesTopologyChannel(
            channelId: 'root',
            displayName: 'Root',
            archived: false,
          ),
          const HermesTopologyChannel(
            channelId: 'child',
            displayName: 'Child',
            archived: false,
          ),
        ]),
      );
      expect(
        (await db.select(db.hermesChannelBindings).get()).every(
          (binding) => !binding.remoteParentKnown,
        ),
        isTrue,
      );

      await repository.applyTopologySnapshot(
        _snapshot([_child('child', parent: 'root'), _root('root')]),
      );
      final bindings = await db.select(db.hermesChannelBindings).get();
      final root = bindings.singleWhere(
        (binding) => binding.channelId == 'root',
      );
      final child = bindings.singleWhere(
        (binding) => binding.channelId == 'child',
      );
      expect(
        (root.remoteParentKnown, root.remoteParentChannelId),
        (true, null),
      );
      expect(
        (child.remoteParentKnown, child.remoteParentChannelId),
        (true, 'root'),
      );
    },
  );

  test(
    'self missing nested cycle and foreign parents publish nothing',
    () async {
      final invalid = <HermesTopologySnapshot>[
        _snapshot([_root('duplicate'), _root('duplicate')]),
        _snapshot([_child('self', parent: 'self')]),
        _snapshot([_child('child', parent: 'missing')]),
        _snapshot([
          _child('grandchild', parent: 'child'),
          _child('child', parent: 'root'),
          _root('root'),
        ]),
        _snapshot([_child('one', parent: 'two'), _child('two', parent: 'one')]),
        HermesTopologySnapshot(
          localDeviceId: 'device-1',
          gateways: [
            HermesTopologyGateway(
              gatewayId: 'gateway-1',
              channels: [_child('child', parent: 'remote-root')],
            ),
            HermesTopologyGateway(
              gatewayId: 'gateway-2',
              channels: [_root('remote-root')],
            ),
          ],
        ),
      ];
      for (final snapshot in invalid) {
        expect(
          () => repository.applyTopologySnapshot(snapshot),
          throwsA(isA<HermesMessengerException>()),
        );
        expect(await db.select(db.hermesGatewayAccounts).get(), isEmpty);
        expect(await db.select(db.hermesChannelBindings).get(), isEmpty);
      }
    },
  );

  test('same remote IDs remain isolated by gateway', () async {
    await repository.applyTopologySnapshot(
      HermesTopologySnapshot(
        localDeviceId: 'device-1',
        gateways: [
          HermesTopologyGateway(
            gatewayId: 'gateway-1',
            channels: [
              _child('child', parent: 'root'),
              _root('root'),
            ],
          ),
          HermesTopologyGateway(
            gatewayId: 'gateway-2',
            channels: [
              _child('child', parent: 'root'),
              _root('root'),
            ],
          ),
        ],
      ),
    );
    final topology = await repository.watchManagementTopology().first;
    expect(topology.gateways, hasLength(2));
    for (final gateway in topology.gateways) {
      final child = gateway.channels.singleWhere(
        (channel) => channel.channelId == 'child',
      );
      final root = gateway.channels.singleWhere(
        (channel) => channel.channelId == 'root',
      );
      expect(child.parent.localConversationId, root.localConversationId);
    }
    expect(
      topology.gateways[0].channels
          .singleWhere((channel) => channel.channelId == 'root')
          .localConversationId,
      isNot(
        topology.gateways[1].channels
            .singleWhere((channel) => channel.channelId == 'root')
            .localConversationId,
      ),
    );
  });

  test(
    'unknown parent with an ID is rejected as corrupt stored state',
    () async {
      await repository.applyTopologySnapshot(
        _snapshot([
          const HermesTopologyChannel(
            channelId: 'channel',
            displayName: 'Channel',
            archived: false,
          ),
        ]),
      );
      await db.customStatement(
        "UPDATE hermes_channel_bindings SET remote_parent_channel_id = 'bad'",
      );

      await expectLater(
        repository.applyTopologySnapshot(
          _snapshot([
            const HermesTopologyChannel(
              channelId: 'channel',
              displayName: 'Changed',
              archived: false,
            ),
          ]),
        ),
        throwsA(isA<HermesMessengerException>()),
      );
      expect(
        (await db.select(db.hermesChannelBindings).getSingle()).displayName,
        'Channel',
      );
    },
  );
}

HermesTopologySnapshot _snapshot(List<HermesTopologyChannel> channels) =>
    HermesTopologySnapshot(
      localDeviceId: 'device-1',
      gateways: [
        HermesTopologyGateway(gatewayId: 'gateway-1', channels: channels),
      ],
    );

HermesTopologyChannel _root(
  String channelId, {
  String? displayName,
  bool archived = false,
}) => HermesTopologyChannel(
  channelId: channelId,
  displayName: displayName ?? channelId,
  archived: archived,
  parent: const HermesTopologyParent.root(),
);

HermesTopologyChannel _child(String channelId, {required String parent}) =>
    HermesTopologyChannel(
      channelId: channelId,
      displayName: channelId,
      archived: false,
      parent: HermesTopologyParent.child(parent),
    );

HermesCachedManagementChannel _cachedChannel(
  HermesCachedManagementTopology topology,
  String gatewayId,
  String channelId,
) => topology.gateways
    .singleWhere((gateway) => gateway.gatewayId == gatewayId)
    .channels
    .singleWhere((channel) => channel.channelId == channelId);

Future<void> _eventually(bool Function() condition) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(Duration.zero);
  }
  fail('condition did not become true');
}

// SPDX-License-Identifier: MIT
// The shared agent rule, driven through the real relay session, the Settings
// refresh and the relay client's list parsing.
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart'
    show HermesGatewayAvailability;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart'
    show ConversationListAvailability;
import 'package:unboundchat/features/chat/domain/engine_ref.dart'
    show HermesEngine;
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/hermes_migration_store.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_management_controller.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_runtime_sync_status.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/test_database.dart';
import 'helpers/hermes_push_test_sources.dart' show SessionClientAuth;

const _owner = 'account-one';
const _device = '11111111-1111-4111-8111-111111111111';
const _otherDevice = '22222222-2222-4222-8222-222222222222';
const _named = 'gateway-1';
const _unreadable = 'gateway-2';
const _ghost = 'gateway-ghost';
const _available = HermesGatewayAvailability.available;
const _unavailable = HermesGatewayAvailability.unavailable;
const _unknown = ConversationListAvailability.unknown;

typedef _Row = (ConversationListAvailability, bool);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('before an applied list a saved Simple agent is "Unknown" and '
      'startable from its stored row; a cold start with no network hides '
      'nothing (rules 1 and 4)', () async {
    final scope = await _Scope.create(
      saved: {_named: _available, _ghost: _unavailable},
      network: NetworkStatus.offline,
    );
    expect(await scope.startSession(), isNull);

    expect(await scope.menu(), {
      _named: (_unknown, true),
      _ghost: (_unknown, false),
    });
    final agents = (await scope.container.read(
      chatEngineCatalogProvider.future,
    )).agents;
    expect(
      agents
          .singleWhere((agent) => agent.engine.gatewayId == _named)
          .canCreateDraft,
      isTrue,
    );
    expect(await scope.settings(), {_named: null, _ghost: null});
  });

  test('an applied list that names an agent whose channels could not be read '
      'keeps it "Offline" and visible in the menu and Settings (H3)', () async {
    final relay = _ListRelay(
      listed: {_named, _unreadable},
      unreadable: {_unreadable},
    );
    final scope = await _Scope.create(
      saved: {_named: _available, _unreadable: _available},
      relay: relay,
    );
    expect(await scope.startSession(), isNotNull);

    expect(await scope.menu(), {
      _named: (ConversationListAvailability.available, true),
      _unreadable: (ConversationListAvailability.unavailable, false),
    });
    expect(await scope.settings(), {_named: true, _unreadable: false});
  });

  test('a Settings list that names an agent whose channels could not be read '
      'keeps it "Offline" and visible in Settings and the menu (H3)', () async {
    final relay = _ListRelay(listed: const {})
      ..management = [_management(_named), _management(_unreadable)]
      ..managementUnreadable = {_unreadable};
    final scope = await _Scope.create(
      saved: {_named: _available, _unreadable: _available},
      relay: relay,
      network: NetworkStatus.offline,
    );
    await scope.refreshSettings();

    expect(await scope.settings(), {_named: false, _unreadable: false});
    expect(await scope.menu(), {
      _named: (ConversationListAvailability.unavailable, false),
      _unreadable: (ConversationListAvailability.unavailable, false),
    });
  });

  test('pin: an applied list that does not name a saved agent hides it in '
      'the menu and in Settings alike (rule 3)', () async {
    final scope = await _Scope.create(
      saved: {_named: _available, _ghost: _available},
      relay: _ListRelay(listed: {_named}),
    );
    expect(await scope.startSession(), isNotNull);

    expect(await scope.menu(), {
      _named: (ConversationListAvailability.available, true),
    });
    expect(await scope.settings(), {_named: true});
  });

  test('every emitted menu frame, store apply first and signal second: a '
      'ghost goes "Unknown" to hidden and an unreadable agent "Unknown" to '
      '"Offline"; no ghost is ever "Offline" (H2, rule 5)', () async {
    final scope = await _Scope.create(
      saved: {_named: _available, _unreadable: _available, _ghost: _available},
      relay: _ListRelay(
        listed: {_named, _unreadable},
        unreadable: {_unreadable},
      ),
    );
    final frames = <Map<String, _Row>>[];
    final recorder = scope.container.listen(
      availableConversationEnginesProvider,
      (_, next) {
        if (next.asData?.value case final rows?) frames.add(_rows(rows));
      },
      fireImmediately: true,
    );
    addTearDown(recorder.close);
    await scope.menu();
    final beforeStart = frames.length;
    expect(frames.last, {
      _named: (_unknown, true),
      _unreadable: (_unknown, true),
      _ghost: (_unknown, true),
    });

    expect(await scope.startSession(), isNotNull);
    await scope.menu();
    expect(frames.length, greaterThan(beforeStart));
    for (final frame in frames) {
      expect(frame[_ghost]?.$1, anyOf(isNull, _unknown), reason: '$frame');
      expect(frame[_unreadable], isNotNull, reason: '$frame');
    }
    expect(frames.last, {
      _named: (ConversationListAvailability.available, true),
      _unreadable: (ConversationListAvailability.unavailable, false),
    });
  });

  test('a pass that returns early without applying its snapshot sets no '
      'freshness: a stored "unknown" ghost stays visible (test 6)', () async {
    final scope = await _Scope.create(
      saved: {_named: _available, _ghost: HermesGatewayAvailability.unknown},
      relay: _ListRelay(listed: {_named}),
      // Proof bound to another device stops the whole legacy pass.
      foreignProof: {_named},
    );
    expect(await scope.startSession(), isNotNull);

    final menu = await scope.menu();
    expect(menu[_ghost], (_unknown, false));
    expect(menu.keys, containsAll([_named, _ghost]));
  });

  test('a throwing sync observer neither disposes the session nor fails '
      'start() (F6)', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final session = HermesRelaySession(
      repository: DriftHermesMessengerRepository(db),
      relay: _ListRelay(listed: {_named}),
      identityGuard: _guard(() => _owner),
      signals: (
        topologyApplied: (_, _) {},
        synchronized: () => throw StateError('observer failed'),
      ),
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );

    await session.start(localDeviceId: _device);
    expect(session.isActive, isTrue);
    await session.synchronizeNow();
    expect(session.isActive, isTrue);
  });

  test('pin: a pass from a session whose owner changed while it ran sets '
      'nothing (F7b)', () async {
    var owner = _owner;
    final relay = _ListRelay(listed: {_named})..hold = Completer<void>();
    final scope = await _Scope.create(
      saved: {_named: _available, _ghost: _available},
      relay: relay,
      currentOwner: () => owner,
    );
    final started = scope.startSession();
    await Future<void>.delayed(Duration.zero);
    owner = 'account-two';
    relay.hold!.complete();
    await started.then<void>((_) {}, onError: (_) {});

    expect((await scope.menu())[_ghost]?.$1, _unknown);
    expect(
      scope.container.read(hermesRuntimeSyncStatusProvider),
      isNot(HermesRuntimeSyncStatus.synchronized),
    );
  });

  test('an agent deleted between two applied passes is hidden on the second '
      'pass (H4)', () async {
    final relay = _ListRelay(listed: {_named, _unreadable});
    final scope = await _Scope.create(
      saved: {_named: _available, _unreadable: _available},
      relay: relay,
    );
    final session = (await scope.startSession())!;
    expect((await scope.menu()).keys, {_named, _unreadable});

    relay.listed = {_named};
    await session.synchronizeNow();
    expect((await scope.menu()).keys, {_named});
    expect((await scope.settings()).keys, {_named});
  });

  test('pin: an agent the Settings list named stays while a later session '
      'pass does not name it: named is the union of sources (H4)', () async {
    final relay = _ListRelay(listed: {_named})
      ..management = [_management(_named), _management(_unreadable)];
    final scope = await _Scope.create(
      saved: {_named: _available, _unreadable: _available},
      relay: relay,
    );
    await scope.refreshSettings();
    expect(await scope.startSession(), isNotNull);

    expect((await scope.menu()).keys, {_named, _unreadable});
    expect((await scope.settings()).keys, {_named, _unreadable});
  });

  test('an applied pass followed by a failed sync keeps the applied list and '
      'the "failed" banner reason (H5)', () async {
    final relay = _ListRelay(listed: {_named, _unreadable});
    final scope = await _Scope.create(
      saved: {_named: _available, _unreadable: _available},
      relay: relay,
    );
    expect(await scope.startSession(), isNotNull);
    relay
      ..listed = {_named}
      ..failPages = true;

    expect(await scope.settingsSync(), isFalse);
    expect(
      scope.container.read(hermesRuntimeSyncStatusProvider),
      HermesRuntimeSyncStatus.failed,
    );
    expect((await scope.menu()).keys, {_named});
  });

  test('a start whose pass applied before it failed still applies the list, '
      'and the banner never reads "synchronized" (H5)', () async {
    final relay = _ListRelay(listed: {_named})..failPages = true;
    final scope = await _Scope.create(
      saved: {_named: _available, _ghost: _available},
      relay: relay,
    );
    await scope.startSession().then<void>((_) {}, onError: (_) {});

    expect((await scope.menu()).keys, {_named});
    expect(
      scope.container.read(hermesRuntimeSyncStatusProvider),
      isNot(HermesRuntimeSyncStatus.synchronized),
    );
  });

  test('a replaced Simple agent keeps its Settings card across topology '
      'passes (H1)', () async {
    const replaced = 'gateway-replaced';
    final scope = await _Scope.create(
      saved: {_named: _available, replaced: _available},
      relay: _ListRelay(listed: {_named}),
      migrations: {replaced: 'binding-replacement'},
    );
    final session = (await scope.startSession())!;
    expect((await scope.settings()).keys, {_named, replaced});

    await session.synchronizeNow();
    expect((await scope.settings()).keys, {_named, replaced});
  });

  test('nothing is hidden in Settings while the E2E route state has failed '
      '(H1)', () async {
    final routes = _Routes();
    final scope = await _Scope.create(
      saved: {_named: _available, _ghost: _available},
      relay: _ListRelay(listed: {_named}),
      routes: routes,
    );
    expect(await scope.startSession(), isNotNull);
    expect((await scope.settings()).keys, {_named});

    routes.failure = StateError('protected routes unreadable');
    scope.container.invalidate(hermesE2eGatewaysProvider);
    expect((await scope.settings()).keys, {_named, _ghost});
  });

  test('a relay list with an unparsable entry hides nothing, on the session '
      'and the Settings path (H7)', () async {
    final relay = _ListRelay(listed: {_named})
      ..parser = _parsingClient([
        _wireGateway(_named),
        {'gatewayId': 'gateway-broken', 'state': 'active'},
      ]);
    final scope = await _Scope.create(
      saved: {_named: _available, _ghost: _available},
      relay: relay,
    );
    expect(await scope.startSession(), isNotNull);
    expect((await scope.menu()).keys, {_named, _ghost});

    await scope.refreshSettings();
    expect((await scope.settings()).keys, {_named, _ghost});
    expect((await scope.menu()).keys, {_named, _ghost});
  });

  test('the client marks a list with an unparsable entry incomplete; a '
      'deleted entry keeps it complete (H7)', () async {
    final broken = _parsingClient([
      _wireGateway(_named),
      {'gatewayId': 'gateway-broken', 'state': 'active'},
    ]);
    expect(hermesRelayListIsComplete(await broken.listActiveGateways()), false);
    expect(
      hermesRelayListIsComplete(await broken.listManagementGateways()),
      isFalse,
    );

    final withDeleted = _parsingClient([
      _wireGateway(_named),
      {..._wireGateway('gateway-gone'), 'state': 'deleted'},
    ]);
    expect(
      hermesRelayListIsComplete(await withDeleted.listActiveGateways()),
      isTrue,
    );
    final management = await withDeleted.listManagementGateways();
    expect(management.map((g) => g.gatewayId), [_named]);
    expect(hermesRelayListIsComplete(management), isTrue);
  });

  test('the client marks a list the relay calls incomplete as incomplete; '
      'without the field it stays complete (#2199)', () async {
    final partial = _parsingClient([_wireGateway(_named)], complete: false);
    final management = await partial.listManagementGateways();
    expect(management.map((g) => g.gatewayId), [_named]);
    expect(hermesRelayListIsComplete(management), isFalse);
    expect(
      hermesRelayListIsComplete(await partial.listActiveGateways()),
      isFalse,
    );

    for (final client in [
      _parsingClient([_wireGateway(_named)]),
      _parsingClient([_wireGateway(_named)], complete: true),
    ]) {
      expect(
        hermesRelayListIsComplete(await client.listManagementGateways()),
        isTrue,
      );
      expect(
        hermesRelayListIsComplete(await client.listActiveGateways()),
        isTrue,
      );
    }

    final malformed = _parsingClient([_wireGateway(_named)], complete: 'no');
    await expectLater(
      malformed.listManagementGateways(),
      throwsA(isA<HermesRelayWireException>()),
    );
  });

  test('a throwing topology observer is logged and neither disposes the '
      'session nor fails start() or a sync (H6)', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final session = _session(
      _ListRelay(listed: {_named}),
      onTopologyApplied: (_, _) => throw StateError('observer failed'),
    );

    await session.start(localDeviceId: _device);
    expect(session.isActive, isTrue);
    await session.synchronizeNow();
    expect(session.isActive, isTrue);
    expect(
      logs.where(
        (line) =>
            line.contains('event=sync.hermes_session.degraded') &&
            line.contains('name=topology_applied'),
      ),
      hasLength(2),
    );
  });

  test('every applied pass names its relay list, a periodic one too; an '
      'unreadable agent is named (H3, H4)', () async {
    final relay = _ListRelay(
      listed: {_named, _unreadable},
      unreadable: {_unreadable},
    );
    final named = <Set<String>>[];
    final session = _session(
      relay,
      onTopologyApplied: (ids, _) => named.add(ids),
      topologyRefreshInterval: const Duration(milliseconds: 20),
    );

    await session.start(localDeviceId: _device);
    expect(named, [
      {_named, _unreadable},
    ]);
    relay.listed = {_named};
    for (var i = 0; i < 100 && named.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(named.last, {_named});
  });

  test('an agent Settings listed not connected is available after a later '
      'session pass lists it connected, with no Settings refresh '
      '(#2268)', () async {
    final relay = _ListRelay(listed: {_named})
      ..management = [_management(_named)];
    final scope = await _Scope.create(
      saved: {_named: _available},
      relay: relay,
    );
    final session = (await scope.startSession())!;
    await scope.refreshSettings();
    expect(await scope.menu(), {
      _named: (ConversationListAvailability.unavailable, false),
    });

    relay.connected = {_named};
    await session.synchronizeNow();
    expect(await scope.menu(), {
      _named: (ConversationListAvailability.available, true),
    });
  });

  test('an agent Settings listed connected is unavailable after a later '
      'session pass lists it not connected, with no Settings refresh '
      '(#2268)', () async {
    final relay = _ListRelay(listed: {_named})
      ..management = [_connected(_named)];
    final scope = await _Scope.create(
      saved: {_named: _available},
      relay: relay,
    );
    final session = (await scope.startSession())!;
    await scope.refreshSettings();
    expect(await scope.menu(), {
      _named: (ConversationListAvailability.available, true),
    });

    relay.connected = const {};
    await session.synchronizeNow();
    expect(await scope.menu(), {
      _named: (ConversationListAvailability.unavailable, false),
    });
  });

  // A "Remove from this device" mark, seeded as a restart
  // would find it. These use no new API, so they also run on slice A.
  group('a removed-from-this-device mark', () {
    test('hides the agent on the first menu frame and in Settings, before '
        'any list and after a restart; an unmarked agent stays "Unknown" '
        '(red test 1)', () async {
      _seedMarks({_ghost});
      for (var start = 0; start < 2; start++) {
        final scope = await _Scope.create(
          saved: {_named: _available, _ghost: _available},
          network: NetworkStatus.offline,
        );
        final frames = _recordMenu(scope);
        expect(await scope.menu(), {_named: (_unknown, true)});
        expect(frames, isNotEmpty);
        for (final frame in frames) {
          expect(frame.keys, [_named], reason: 'start $start: $frame');
        }
        expect(await scope.settings(), {_named: null});
        expect(await _storedMarks(), [_markDigest(_ghost)]);
      }
    });

    test('hides in Settings while the E2E state is loading and after it '
        'failed, as in the menu once it is known (T4)', () async {
      _seedMarks({_ghost});
      final routes = _Routes()..hold = Completer<void>();
      final scope = await _Scope.create(
        saved: {_named: _available, _ghost: _available},
        network: NetworkStatus.offline,
        routes: routes,
      );
      expect(await scope.settings(), {_named: null});

      routes
        ..failure = StateError('protected routes unreadable')
        ..hold!.complete();
      scope.container.invalidate(hermesE2eGatewaysProvider);
      expect(await scope.settings(), {_named: null});

      routes.failure = null;
      scope.container.invalidate(hermesE2eGatewaysProvider);
      expect(await scope.settings(), {_named: null});
      expect((await scope.menu()).keys, [_named]);
    });

    test('stays hidden after a topology pass stores the agent available; it '
        'shows once the relay reports it connected, the mark is cleared '
        'once, and a restart shows it (red test 2, T6, R2 menu)', () async {
      _seedMarks({_ghost});
      final logs = _recordLogs();
      final relay = _ListRelay(listed: {_named, _ghost});
      final scope = await _Scope.create(
        saved: {_named: _available, _ghost: _available},
        relay: relay,
      );
      expect(await scope.startSession(), isNotNull);
      expect((await scope.menu()).keys, [_named]);
      expect((await scope.settings()).keys, [_named]);

      relay.management = [_management(_named), _connected(_ghost)];
      await scope.refreshSettings();
      expect(await scope.menu(), {
        _named: (ConversationListAvailability.unavailable, false),
        _ghost: (ConversationListAvailability.available, true),
      });
      expect(await scope.settings(), {_named: false, _ghost: true});
      await pumpEventQueue();
      expect(await _storedMarks(), isNull);
      await scope.refreshSettings();
      await pumpEventQueue();
      expect(
        logs.where((line) => line.contains('outcome=shown')),
        hasLength(1),
      );

      final restarted = await _Scope.create(
        saved: {_named: _available, _ghost: _available},
        network: NetworkStatus.offline,
      );
      expect((await restarted.menu()).keys, unorderedEquals([_named, _ghost]));
    });

    test('shows the agent and clears the mark once a session pass lists it '
        'connected, with no Settings refresh (#2268)', () async {
      _seedMarks({_ghost});
      final relay = _ListRelay(listed: {_named, _ghost});
      final scope = await _Scope.create(
        saved: {_named: _available, _ghost: _available},
        relay: relay,
      );
      final session = (await scope.startSession())!;
      expect((await scope.menu()).keys, [_named]);

      relay.connected = {_ghost};
      await session.synchronizeNow();
      await pumpEventQueue();
      expect(await scope.menu(), {
        _named: (ConversationListAvailability.available, true),
        _ghost: (ConversationListAvailability.available, true),
      });
      expect(await _storedMarks(), isNull);
    });

    test('drops a listed agent with no saved row from the menu; connected '
        'brings it back (T1, R2 discovered)', () async {
      _seedMarks({_ghost});
      final relay = _ListRelay(listed: const {})
        ..management = [_management(_named), _management(_ghost)];
      final scope = await _Scope.create(
        saved: const {},
        relay: relay,
        network: NetworkStatus.offline,
      );
      await scope.refreshSettings();
      expect(await scope.menu(), {
        _named: (ConversationListAvailability.unavailable, false),
      });

      relay.management = [_management(_named), _connected(_ghost)];
      await scope.refreshSettings();
      expect(await scope.menu(), {
        _named: (ConversationListAvailability.unavailable, false),
        _ghost: (ConversationListAvailability.available, true),
      });
    });

    test(
      'drops a Settings card the relay lists disconnected, and its saved '
      'id from containsGateway; connected keeps both (T2, R2 Settings)',
      () async {
        _seedMarks({_ghost});
        final relay = _ListRelay(listed: const {})
          ..management = [_management(_named), _management(_ghost)];
        final scope = await _Scope.create(
          saved: {_named: _available, _ghost: _available},
          relay: relay,
          network: NetworkStatus.offline,
        );
        await scope.refreshSettings();
        final controller = scope.container.read(
          hermesManagementControllerProvider.notifier,
        );
        expect(await scope.settings(), {_named: false});
        expect(controller.containsGateway(_named), isTrue);
        expect(controller.containsGateway(_ghost), isFalse);

        relay.management = [_management(_named), _connected(_ghost)];
        await scope.refreshSettings();
        expect(await scope.settings(), {_named: false, _ghost: true});
        expect(controller.containsGateway(_ghost), isTrue);
      },
    );

    test('of another partition never applies (invariant 4)', () async {
      SharedPreferences.setMockInitialValues({
        _markKey('account-two'): [_markDigest(_ghost, owner: 'account-two')],
      });
      final scope = await _Scope.create(
        saved: {_named: _available, _ghost: _available},
        network: NetworkStatus.offline,
      );
      expect((await scope.menu()).keys, unorderedEquals([_named, _ghost]));
      expect((await scope.settings()).keys, unorderedEquals([_named, _ghost]));
    });
  });
}

HermesRelayManagementGateway _connected(String id) =>
    HermesRelayManagementGateway(
      gatewayId: id,
      connected: true,
      createdAt: DateTime.utc(2026, 11, 18),
    );

String _markKey(String owner) =>
    'local_data_account_v1.'
    '${LocalDataIdentity.authenticated(owner).namespace}.'
    'hermes_removed_gateways_v1';

/// The plan's digest, computed here so these tests need no new API.
String _markDigest(String id, {String owner = _owner}) => sha256
    .convert(
      utf8.encode(
        'unboundchat-removed-gateway:v1:'
        '${LocalDataIdentity.authenticated(owner).namespace}:$id',
      ),
    )
    .toString();

void _seedMarks(Set<String> ids) => SharedPreferences.setMockInitialValues({
  _markKey(_owner): [for (final id in ids) _markDigest(id)],
});

Future<List<String>?> _storedMarks() async =>
    (await SharedPreferences.getInstance()).getStringList(_markKey(_owner));

List<Map<String, _Row>> _recordMenu(_Scope scope) {
  final frames = <Map<String, _Row>>[];
  final recorder = scope.container.listen(
    availableConversationEnginesProvider,
    (_, next) {
      if (next.asData?.value case final rows?) frames.add(_rows(rows));
    },
    fireImmediately: true,
  );
  addTearDown(recorder.close);
  return frames;
}

List<String> _recordLogs() {
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  return logs;
}

Map<String, _Row> _rows(List<AvailableConversationEngine> rows) => {
  for (final row in rows)
    if (row.engine case HermesEngine(:final gatewayId))
      gatewayId: (row.availability, row.available),
};

SyncIdentityGuard _guard(String Function() owner) => SyncIdentityGuard(
  identity: LocalDataIdentity.authenticated(_owner),
  currentSupabaseUserId: owner,
);

HermesRelayManagementGateway _management(String id) =>
    HermesRelayManagementGateway(
      gatewayId: id,
      connected: false,
      createdAt: DateTime.utc(2026, 11, 18),
    );

Map<String, Object?> _wireGateway(String id) => {
  'gatewayId': id,
  'state': 'active',
  'connected': true,
  'createdAt': 1,
  'channelCount': 1,
  'deviceCount': 1,
  'queuedMessageCount': 0,
  'undeliveredEventCount': 0,
  'undeliveredBytes': 0,
};

HermesRelayClient _parsingClient(List<Object?> gateways, {Object? complete}) =>
    HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: Dio()
        ..httpClientAdapter = _GatewayListAdapter(gateways, complete: complete),
      auth: SessionClientAuth(),
    );

HermesRelaySession _session(
  _ListRelay relay, {
  required void Function(Set<String>, Set<String>) onTopologyApplied,
  Duration topologyRefreshInterval = const Duration(minutes: 5),
}) {
  final db = createTestDatabase();
  addTearDown(db.close);
  final session = HermesRelaySession(
    repository: DriftHermesMessengerRepository(db),
    relay: relay,
    identityGuard: _guard(() => _owner),
    topologyRefreshInterval: topologyRefreshInterval,
    signals: (topologyApplied: onTopologyApplied, synchronized: () {}),
  );
  addTearDown(() => session.dispose(cause: HermesSocketRetireCause.lifecycle));
  return session;
}

final class _Scope {
  _Scope(this.container);

  final ProviderContainer container;

  static Future<_Scope> create({
    required Map<String, HermesGatewayAvailability> saved,
    _ListRelay? relay,
    NetworkStatus network = NetworkStatus.online,
    Set<String> foreignProof = const {},
    Map<String, String>? migrations,
    _Routes? routes,
    String Function()? currentOwner,
  }) async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftHermesMessengerRepository(db);
    for (final MapEntry(key: id, value: availability) in saved.entries) {
      final foreign = foreignProof.contains(id);
      // Each saved agent has a chat, so Settings keeps its card even when
      // it is stored unavailable.
      await repository.bindChannel(
        gatewayId: id,
        localDeviceId: foreign ? _otherDevice : _device,
        channelId: 'channel-$id',
        displayName: 'Helper',
      );
      await (db.update(
        db.hermesGatewayAccounts,
      )..where((row) => row.gatewayId.equals(id))).write(
        HermesGatewayAccountsCompanion(
          availability: Value(availability),
          deviceGeneration: Value(foreign ? 'generation-1' : null),
        ),
      );
    }
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        currentUserProvider.overrideWithValue(
          User(
            id: _owner,
            appMetadata: const {},
            userMetadata: const {},
            aud: 'authenticated',
            createdAt: DateTime.utc(2026, 9, 2).toIso8601String(),
          ),
        ),
        hermesRelayClientProvider.overrideWithValue(
          relay ?? _ListRelay(listed: const {}),
        ),
        hermesRelayLocalDeviceIdProvider.overrideWith((_) async => _device),
        hermesMessengerRepositoryProvider.overrideWithValue(repository),
        syncIdentityGuardProvider.overrideWithValue(
          _guard(currentOwner ?? () => _owner),
        ),
        networkStatusProvider.overrideWith((ref) => network),
        databaseProvider.overrideWithValue(db),
        modelsProvider.overrideWithValue([]),
        hermesConversationThreadsNegotiatedProvider.overrideWithValue(true),
        hermesManagementAccessProvider.overrideWithValue(
          HermesManagementAccess.ready,
        ),
        if (migrations != null)
          hermesMigrationsProvider.overrideWith((_) async => migrations),
        if (routes != null)
          hermesE2eGatewaysProvider.overrideWith((_) async {
            await routes.hold?.future;
            if (routes.failure case final failure?) throw failure;
            return const <String, dynamic>{};
          }),
      ],
    );
    addTearDown(container.dispose);
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated(_owner));
    final catalog = container.listen(chatEngineCatalogProvider, (_, _) {});
    addTearDown(catalog.close);
    final controller = container.listen(
      hermesManagementControllerProvider,
      (_, _) {},
    );
    addTearDown(controller.close);
    return _Scope(container);
  }

  Future<HermesRelaySession?> startSession() {
    final keep = container.listen(hermesRelaySessionProvider, (_, _) {});
    addTearDown(keep.close);
    return container.read(hermesRelaySessionProvider.future);
  }

  /// Hermes rows of the side menu: (label state, startable).
  Future<Map<String, _Row>> menu() async {
    await pumpEventQueue();
    return _rows(
      await container.read(availableConversationEnginesProvider.future),
    );
  }

  /// Settings → Agents cards by gateway id, with their `connected` status.
  Future<Map<String, bool?>> settings() async {
    await pumpEventQueue();
    return {
      for (final gateway
          in container.read(hermesManagementControllerProvider).gateways)
        gateway.gatewayId: gateway.connected,
    };
  }

  Future<void> refreshSettings() async {
    await pumpEventQueue();
    await container.read(hermesManagementControllerProvider.notifier).refresh();
  }

  Future<bool> settingsSync() async {
    final operation = container
        .read(hermesManagementRemoteRepositoryProvider)!
        .beginOperation();
    try {
      return await operation.synchronizeRuntime();
    } finally {
      operation.close();
    }
  }
}

final class _ListRelay
    implements HermesRelayTransport, HermesRelayManagementTransport {
  _ListRelay({required this.listed, this.unreadable = const {}});

  Set<String> listed;
  final Set<String> unreadable;
  bool failPages = false;
  Completer<void>? hold;
  HermesRelayClient? parser;
  List<HermesRelayManagementGateway> management = const [];
  Set<String> managementUnreadable = const {};

  /// Ids the session's gateway list reports connected. Null follows
  /// [management], as the real relay answers both lists from one state.
  Set<String>? connected;

  static const _readFailure = HermesRelayTransportException(
    HermesRelayTransportFailure.remoteRejected,
    statusCode: 500,
    requestStage: HermesRelayRequestStage.channels,
  );

  @override
  Future<List<HermesRelayGateway>> listActiveGateways() async {
    await hold?.future;
    if (parser case final parser?) return parser.listActiveGateways();
    final connectedIds =
        connected ??
        {
          for (final gateway in management)
            if (gateway.connected) gateway.gatewayId,
        };
    return [
      for (final id in listed)
        HermesRelayGateway(
          gatewayId: id,
          active: true,
          connected: connectedIds.contains(id),
        ),
    ];
  }

  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) async {
    if (unreadable.contains(gatewayId)) throw _readFailure;
    return [
      HermesRelayChannel(
        gatewayId: gatewayId,
        channelId: 'channel-$gatewayId',
        displayName: 'Helper',
        archived: false,
      ),
    ];
  }

  @override
  Future<HermesRelayDevice> registerDevice(
    String gatewayId,
    String deviceId,
  ) async => HermesRelayDevice(deviceId: deviceId, createdAt: 1);

  @override
  Future<HermesRelayLiveSocket> openLive({
    required String gatewayId,
    required String deviceId,
  }) async => _Socket();

  @override
  Future<HermesRelayEventPage> pageEvents({
    required String gatewayId,
    required String deviceId,
    required int afterCursor,
    int limit = 50,
  }) async {
    if (failPages) throw StateError('event page failed');
    return HermesRelayEventPage(events: const [], nextCursor: afterCursor);
  }

  @override
  Future<void> acknowledge({
    required String gatewayId,
    required String deviceId,
    required int throughCursor,
  }) async {}

  @override
  Future<HermesRelaySubmission> submitText({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String text,
  }) => throw UnimplementedError();

  @override
  Future<void> putPushToken({
    required String gatewayId,
    required String deviceId,
    required HermesPushToken token,
  }) async {}

  @override
  Future<void> deletePushToken({
    required String gatewayId,
    required String deviceId,
  }) async {}

  @override
  Future<List<HermesRelayManagementGateway>> listManagementGateways() async {
    if (parser case final parser?) return parser.listManagementGateways();
    return management;
  }

  @override
  Future<List<HermesRelayManagementChannel>> listManagementChannels(
    String gatewayId,
  ) async {
    if (managementUnreadable.contains(gatewayId)) throw _readFailure;
    return const [];
  }

  @override
  Future<HermesRelayEnrollmentCode> issueEnrollmentCode() =>
      throw UnimplementedError();

  @override
  Future<HermesRelayManagementChannel> createChannel({
    required String gatewayId,
    required String displayName,
  }) => throw UnimplementedError();

  @override
  Future<HermesRelayManagementChannel> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) => throw UnimplementedError();

  @override
  Future<HermesRelayManagementChannel> setArchived({
    required String gatewayId,
    required String channelId,
    required bool archived,
  }) => throw UnimplementedError();

  @override
  Future<void> deleteChannel({
    required String gatewayId,
    required String channelId,
  }) => throw UnimplementedError();

  @override
  Future<void> revokeGateway(String gatewayId) => throw UnimplementedError();
}

/// Protected E2E routes: empty until [failure] makes the next read fail.
/// [hold] keeps the read loading.
final class _Routes {
  Object? failure;
  Completer<void>? hold;
}

final class _Socket implements HermesRelayLiveSocket {
  final _frames = StreamController<Object?>();

  @override
  Stream<Object?> get frames => _frames.stream;

  @override
  Future<void> get ready async {}

  @override
  Future<void> close() => _frames.close();
}

/// Answers the relay gateway list, the same body for both list endpoints.
final class _GatewayListAdapter implements HttpClientAdapter {
  _GatewayListAdapter(this.gateways, {this.complete});

  final List<Object?> gateways;

  /// The reply's top-level `complete` field; null leaves it out.
  final Object? complete;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode({'gateways': gateways, 'complete': ?complete}),
    200,
    headers: const {
      'content-type': ['application/json'],
    },
  );

  @override
  void close({bool force = false}) {}
}

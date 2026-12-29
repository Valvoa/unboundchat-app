// SPDX-License-Identifier: MIT
import '../../../support/e2e_controller_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_dispatch.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import '../../../helpers/hermes_runtime_fixture.dart';
import 'trusted_add_auto_readd_fixture.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/services/e2e/add_code_owner.dart';
import 'package:unboundchat/services/e2e/add_code_deadline.dart';
import 'package:unboundchat/services/e2e/add_code_refresh.dart';
import 'package:unboundchat/services/e2e/add_code_wire.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_device_port.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_devices.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_owner.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_history.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_session.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_evidence_reader.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_relay.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_survivor.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Pending implements HttpClientAdapter {
  Future<Map<String, dynamic>> Function(Map<String, dynamic>)? evidence;
  final requests = <Map<String, dynamic>>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions r,
    Stream<Uint8List>? s,
    Future<void>? cancel,
  ) async {
    final request = protocolMap(jsonDecode(r.data as String));
    requests.add(request);
    return ResponseBody.fromString(
      canonicalString(
        evidence == null
            ? {
                'type': 'add_auto_read_pending',
                'request_id': request['request']['body']['request_id'],
              }
            : await evidence!(protocolMap(request['request'])),
      ),
      200,
    );
  }

  @override
  void close({bool force = false}) {}
}

class _MembershipPort implements HermesE2eDevicePort {
  _MembershipPort(this.handle);
  final Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)
  handle;
  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) => handle(operation, body);
  @override
  Future<Map<String, dynamic>> pairOffer(
    String actionId, {
    Map<String, dynamic>? codeRequest,
  }) async => throw StateError('already published');
}

class _LegacyPort implements AddCodeOwnerPort {
  _LegacyPort(this.status);
  final Map<String, dynamic> status;
  int approvals = 0;
  int protocolSends = 0;
  bool failNextStatus = false;
  Future<E2eDeviceChange> Function(Future<void> Function())? continueAction;
  @override
  Future<E2eAddAuthority> authority() async => E2eAddAuthority.allowed;
  @override
  Future<Map<String, dynamic>> offer(Map<String, dynamic> request) async {
    protocolSends++;
    throw StateError('group already published');
  }

  @override
  Future<Map<String, dynamic>> frame(Map<String, dynamic> frame) async {
    protocolSends++;
    return {
      'type': 'add_code_deleted',
      'locator': frame['locator'],
      'record_hash': frame['record_hash'],
    };
  }

  @override
  Future<Map<String, dynamic>> request(
    String op,
    Map<String, dynamic> body,
  ) async {
    protocolSends++;
    if (op == 'trusted_add_status' && failNextStatus) {
      failNextStatus = false;
      throw TimeoutException('lost_status_reply');
    }
    if (op == 'trusted_add_approve') {
      approvals++;
      status['approval'] = body['approval'];
    }
    return status;
  }

  @override
  Future<E2eDeviceChange> continueMembership(
    String pair,
    Map<String, dynamic> device,
    Future<void> Function() authorize,
  ) async {
    protocolSends++;
    return continueAction == null
        ? E2eDeviceChange.pending
        : await continueAction!(authorize);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final v = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
    ),
  );
  final a = protocolMap(
    jsonDecode(
      File(
        'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
      ).readAsStringSync(),
    ),
  );
  Map<String, dynamic> copy(dynamic x) =>
      protocolMap(jsonDecode(jsonEncode(x)));
  Map<String, dynamic> bootstrap(String name) => copy(
    (a['bootstraps'] as List).firstWhere(
      (b) => b['value']['operation'] == name,
    )['value']['body'],
  );
  late SecureProtocolStore store;
  late BindingKeys keys;
  late TrustedAddAutoRelay relay;
  late _Pending remote;
  late List<String> logs;
  final actors = <TrustedAddAutoOwner>[];
  var run = 0;
  setUp(() async {
    run++;
    FlutterSecureStorage.setMockInitialValues({});
    await SecureProtocolStore.wipeIdentity(
      const LocalDataIdentity.guest(),
      const FlutterSecureStorage(),
    );
    store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-vector',
      requireCurrent: () {},
    );
    keys = BindingKeys(store.related(ProtocolRecord.authority));
    final who = (v['predecessor']['body']['devices'] as List).singleWhere(
      (d) => d['id'] == v['requester'],
    );
    await keys.store.transaction((s) async {
      s.addAll({
        'signing': base64Encode(unhex(v['seeds']['survivor'])),
        'ownerSeed': base64Encode(unhex(v['seeds']['owner'])),
        'encryption': base64Encode(List.filled(32, 12)),
        'endpoint': who['id'],
        'keyId': who['key_id'],
        'admin': who['admin'],
      });
    });
    await store.transaction(
      (s) => pinDeviceList(
        s,
        copy(v['predecessor']),
        v['predecessor']['body']['owner_key'],
      ),
    );
    remote = _Pending();
    relay = TrustedAddAutoRelay(
      origin: Uri.parse(v['ticket']['origin']),
      enabled: true,
      dio: Dio()..httpClientAdapter = remote,
    );
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() async {
    for (final actor in actors) {
      await actor.close();
    }
    actors.clear();
    relay.close();
    AppLogger.instance.clearSessionSink();
  });
  TrustedAddAutoOwner owner(
    AddAutoAppRequest request, {
    Future<bool> Function()? eligible,
    Future<List<Map<String, dynamic>>> Function()? history,
    AddCodeOwner? legacy,
    bool automatic = false,
    int Function()? clock,
  }) {
    final o = TrustedAddAutoOwner(
      store: store,
      keys: keys,
      relay: relay,
      eligible: eligible ?? () async => true,
      history: history ?? () async => [copy(v['predecessor'])],
      request: request,
      frame: (_) async => throw StateError('already published'),
      rotate: (_, _, _) async {},
      now: clock ?? () => v['now'],
      automatic: automatic,
      legacy: legacy,
      deadlineNamespace: 'workflow$run',
    );
    actors.add(o);
    return o;
  }

  Future<void> published(TrustedAddAutoOwner o) async {
    await keys.retainAddAutoReadKey(v['ticket']['group_id'] as String);
    await o.session.create(copy(v['creation']), v['code'], [
      copy(v['predecessor']),
    ]);
    final put = await o.session.publication(bootstrap('offer_bundle'), 1);
    await o.session.stored({
      'type': 'add_auto_group_stored',
      'group_id': put['group_id'],
      'route_hash': put['route_hash'],
      'r6_record_hash': hex(await sha256(canonical(put['r6_record']))),
      'r7_record_hash': hex(await sha256(canonical(put['r7_record']))),
    }, 1);
    await o.session.ready(copy(v['ready']), 1);
    await store.transaction((s) async => s['addAuto']['statusReads'] = 0);
  }

  for (final upgrade in [false, true]) {
    for (final cancels in [1, 2, 3]) {
      test(
        'early failure cancel reopens and publishes, upgrade=$upgrade, cancels=$cancels',
        () async {
          var recovered = false;
          var created = 0;
          final publication = ReaddPublication(
            bootstrap('offer_bundle'),
            unhex(v['seeds']['connector']),
            store,
          );
          final dispatch = TrustedAddAutoDispatch(
            legacy: _NoLegacyReadd(),
            owner: true,
            savedAuto: () async =>
                (await store.readSnapshot())['addAuto'] != null,
            savedLegacy: () async => false,
            available: () async => true,
            makeAuto: () {
              created++;
              final o = TrustedAddAutoOwner(
                store: store,
                keys: keys,
                relay: relay,
                eligible: () async => !upgrade || recovered,
                history: () async {
                  if (!recovered) throw TimeoutException('history unavailable');
                  return [copy(v['predecessor'])];
                },
                request: (operation, body, _) async =>
                    operation == 'trusted_add_auto_offer'
                    ? publication.offer(body)
                    : {'authorization': null},
                frame: publication.stored,
                rotate: (_, _, _) async {},
                now: () => v['now'],
                automatic: false,
                deadlineNamespace: 'earlyReopen$run',
              );
              actors.add(o);
              return o;
            },
          );
          final controllerFixture =
              E2eControllerFixture<AddCodeController, AddCodeState>(
                () => AddCodeController((ref) => dispatch),
              );
          final controller = controllerFixture.notifier;

          await controller.start();
          expect(
            controller.view.phase,
            upgrade ? AddCodePhase.upgradeRequired : AddCodePhase.unavailable,
          );
          expect((await store.readSnapshot())['addAuto'], isNull);
          // Start every rejection before awaiting any of them.
          await Future.wait([
            for (var i = 0; i < cancels; i++)
              controller.reject(mismatch: false),
          ]);
          expect(controller.view.phase, AddCodePhase.cancelled);
          expect(controller.view.isTerminal, isTrue);

          recovered = true;
          await controller.resumeOrReplace();
          expect(created, 2);
          expect(controller.view.phase, AddCodePhase.showingCode);
          expect(controller.view.code, isNotEmpty);
          expect(controller.localCancelRequested, isFalse);
          final saved = (await store.readSnapshot())['addAuto'];
          expect(saved['stored'], isNotNull);
          expect(saved['ready'], isNotNull);
          expect(store.isAddAutoRejected(saved['group']), isFalse);
          expect(logs.join(), isNot(contains('intent_invalidated')));
          expect(logs.join(), contains('event=add_auto.publish.ok'));
          expect(
            logs.where(
              (l) => l.contains(
                upgrade
                    ? 'event=add_auto.read.blocked'
                    : 'event=add_auto.read.timed_out',
              ),
            ),
            hasLength(1),
          );
        },
      );
    }
  }

  for (final retry in [false, true]) {
    test('cancel fences in-flight creation, checkAgain=$retry', () async {
      var historyReads = 0;
      var offers = 0;
      final entered = Completer<void>();
      final release = Completer<List<Map<String, dynamic>>>();
      final o = owner(
        (_, _, _) async {
          offers++;
          return bootstrap('offer_bundle');
        },
        history: () async {
          if (++historyReads == 1 && retry) {
            throw TimeoutException('history unavailable');
          }
          entered.complete();
          return release.future;
        },
      );
      final controllerFixture =
          E2eControllerFixture<AddCodeController, AddCodeState>(
            () => AddCodeController((ref) => o),
          );
      final controller = controllerFixture.notifier;

      if (retry) {
        await controller.start();
        expect(controller.view.phase, AddCodePhase.unavailable);
      }
      final creating = retry ? controller.check() : controller.start();
      await entered.future;
      try {
        expect(controller.view.phase, AddCodePhase.creating);
        expect((await store.readSnapshot())['addAuto'], isNull);
        await controller.reject(mismatch: false);
      } finally {
        release.complete([copy(v['predecessor'])]);
        await creating;
      }
      final saved = (await store.readSnapshot())['addAuto'];
      expect(saved, isNotNull);
      expect(store.isAddAutoRejected(saved['group']), isTrue);
      expect(saved['bundle'], isNull);
      expect(saved['stored'], isNull);
      expect(controller.view.code, isEmpty);
      expect(controller.view.phase, AddCodePhase.unknown);
      expect(offers, 1);
      expect(logs.join(), contains('intent_invalidated'));
      await expectLater(
        o.session.publication(bootstrap('offer_bundle'), saved['generation']),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'intent_invalidated',
          ),
        ),
      );
    });
  }

  test(
    'fresh owner history timeout is unavailable and start can retry',
    () async {
      var historyFails = true;
      final offers = <Map<String, dynamic>>[];
      final o = owner(
        (operation, body, _) async {
          expect(operation, 'trusted_add_auto_offer');
          offers.add(body);
          // Stop at publication: the fresh operation must already be durable.
          throw TimeoutException('publication unavailable');
        },
        automatic: true,
        history: () async {
          if (historyFails) throw TimeoutException('history unavailable');
          return [copy(v['predecessor'])];
        },
      );
      var changes = 0;
      o.onChanged = () => changes++;

      await o.start();
      expect(o.view.phase, AddCodePhase.unavailable);
      expect(o.view.outcome, AddCodeOutcome.refused);
      expect(o.view.isTerminal, isFalse);
      expect(o.view.automatic, isTrue);
      expect(changes, 1);
      expect((await store.readSnapshot())['addAuto'], isNull);
      expect(offers, isEmpty);
      expect(
        logs.where((l) => l.contains('event=add_auto.read.timed_out')),
        hasLength(1),
      );
      expect(logs.join(), contains('errorCode=outcome_unknown'));

      historyFails = false;
      await o.start();
      expect(offers, hasLength(1));
      final saved = (await store.readSnapshot())['addAuto'];
      expect(saved['creation'], offers.single);
      expect(saved['code'], isNotEmpty);
      expect(o.view.phase, AddCodePhase.unknown);
      expect(o.view.isTerminal, isFalse);
      expect(logs.join(), contains('event=add_auto.publish.ok'));
    },
  );

  for (final doubleCheck in [false, true]) {
    test(
      'fresh owner check retries history timeout, doubleCheck=$doubleCheck',
      () async {
        var historyReads = 0;
        final retryEntered = Completer<void>();
        final retryHistory = Completer<List<Map<String, dynamic>>>();
        final offers = <Map<String, dynamic>>[];
        final phases = <AddCodePhase>[];
        final o = owner(
          (operation, body, _) async {
            expect(operation, 'trusted_add_auto_offer');
            offers.add(body);
            throw TimeoutException('publication unavailable');
          },
          history: () async {
            if (++historyReads == 1) {
              throw TimeoutException('history unavailable');
            }
            if (!retryEntered.isCompleted) retryEntered.complete();
            return retryHistory.future;
          },
        );
        o.onChanged = () => phases.add(o.view.phase);
        await o.start();
        expect(o.view.phase, AddCodePhase.unavailable);
        expect((await store.readSnapshot())['addAuto'], isNull);

        final checks = [o.check(), if (doubleCheck) o.check()];
        try {
          await retryEntered.future.timeout(const Duration(seconds: 1));
          expect(o.view.phase, AddCodePhase.creating);
          expect(historyReads, 2);
        } finally {
          retryHistory.complete([copy(v['predecessor'])]);
          await Future.wait(checks);
        }
        expect(offers, hasLength(1));
        final saved = (await store.readSnapshot())['addAuto'];
        expect(saved['creation'], offers.single);
        expect(saved['code'], isNotEmpty);
        expect(o.view.phase, AddCodePhase.unknown);
        expect(phases, contains(AddCodePhase.creating));
        // The retry's publication timeout uses the existing read trace.
        expect(
          logs.where((l) => l.contains('event=add_auto.read.timed_out')),
          hasLength(2),
        );
      },
    );
  }

  test('fresh owner check does not retry upgrade required', () async {
    var eligibilityChecks = 0;
    final o = owner(
      (_, _, _) async => fail('terminal owner must not publish'),
      eligible: () async => ++eligibilityChecks > 1,
      history: () async => fail('terminal owner must not fetch history'),
    );
    await o.start();
    expect(o.view.phase, AddCodePhase.upgradeRequired);
    await o.check();
    expect(eligibilityChecks, 1);
    expect(o.view.phase, AddCodePhase.upgradeRequired);
    expect((await store.readSnapshot())['addAuto'], isNull);
  });

  test('fresh owner check does not retry after close', () async {
    var historyReads = 0;
    final o = owner(
      (_, _, _) async => fail('closed owner must not publish'),
      history: () async {
        historyReads++;
        throw TimeoutException('history unavailable');
      },
    );
    await o.start();
    expect(o.view.phase, AddCodePhase.unavailable);
    await o.close();
    await o.check();
    expect(historyReads, 1);
    expect((await store.readSnapshot())['addAuto'], isNull);
  });

  test('fresh owner history timeout allows cancel and close', () async {
    final o = owner(
      (_, _, _) async => fail('no offer before history succeeds'),
      automatic: true,
      history: () async => throw TimeoutException('history unavailable'),
    );
    final controllerFixture =
        E2eControllerFixture<AddCodeController, AddCodeState>(
          () => AddCodeController((ref) => o),
        );
    final controller = controllerFixture.notifier;

    await controller.start();
    expect(controller.view.phase, AddCodePhase.unavailable);
    expect(controller.view.outcome, AddCodeOutcome.refused);

    await controller.reject(mismatch: false);
    expect(controller.localCancelRequested, isTrue);
    expect(controller.view.phase, AddCodePhase.cancelled);
    expect(controller.view.isTerminal, isTrue);
    await o.close();
    await o.start();
    expect((await store.readSnapshot())['addAuto'], isNull);
    expect(
      logs.where((l) => l.contains('event=add_auto.read.timed_out')),
      hasLength(1),
    );
  });

  test('fresh owner eligibility refusal requires upgrade', () async {
    final o = owner(
      (_, _, _) async => fail('ineligible owner must not publish'),
      automatic: true,
      eligible: () async => false,
      history: () async => fail('ineligible owner must not fetch history'),
    );
    var changes = 0;
    o.onChanged = () => changes++;

    await o.start();
    expect(o.view.phase, AddCodePhase.upgradeRequired);
    expect(o.view.isTerminal, isTrue);
    expect(o.view.automatic, isTrue);
    expect(changes, 1);
    expect((await store.readSnapshot())['addAuto'], isNull);
    expect(
      logs.where((l) => l.contains('event=add_auto.read.blocked')),
      hasLength(1),
    );
    expect(logs.join(), contains('errorCode=upgrade_required'));
  });

  for (final push in [false, true]) {
    test(
      'r6 sibling winner wakes automatic owner without SAS consent, push=$push',
      () async {
        final r6 = a['grouped_r6_lifecycle'];
        final status = <String, dynamic>{
          'pair_id': r6['context']['pair_id'],
          'offer_hash': r6['context']['offer_hash'],
          'state': 'joiner_confirmed',
          'proof': null,
          'readiness': r6['ready'],
          'comparison': r6['comparison'],
          'approval': null,
          'approval_hash': null,
          'list': null,
          'plan_binding': null,
          'receipt': null,
          'terminal': null,
          'missing_survivors': <Object?>[],
          'plan_id': null,
        };
        final port = _LegacyPort(status);
        final legacy = AddCodeOwner(
          store: store,
          keys: keys,
          journal: store.related(ProtocolRecord.addCodeRejection),
          port: port,
          origin: v['ticket']['origin'],
          now: () => v['now'],
          automatic: false,
        );
        addTearDown(legacy.close);
        final o = owner(
          (operation, _, _) async => operation == 'trusted_add_status'
              ? status
              : {'authorization': null},
          legacy: legacy,
          automatic: true,
        );
        await published(o);
        await o.start();
        expect(o.view.phase, AddCodePhase.showingCode);
        status['proof'] = r6['pair_proof'];
        if (push) {
          AddCodeDelivery.delivered(
            store.binding,
            r6['context']['pair_id'],
            'saved-sibling-notice',
          );
        }
        final until = Stopwatch()..start();
        while (o.view.phase != AddCodePhase.comparing &&
            until.elapsedMilliseconds < 1500) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(o.view.phase, AddCodePhase.comparing);
        expect(port.approvals, 0);
        expect((await store.readSnapshot())['addCode']['localConsent'], isNull);
        expect((await store.readSnapshot())['addAuto']['approval'], isNull);
      },
    );
  }

  test('archived owner shares an outstanding endpoint observation', () async {
    final o = owner((_, _, _) async => {'authorization': null});
    await published(o);
    final request = await o.session.evidenceRequest(1);
    await o.session.reject(1);
    await store.transaction((s) async {
      s['r7OwnerHistory'] = {v['ticket']['group_id']: s.remove('addAuto')};
      s['addAuto'] = {'group': 'ff' * 16};
    });
    final entered = Completer<void>(), release = Completer<void>();
    var fetches = 0;
    final live = trustedAddAutoEvidenceReader.read(
      store: store,
      request: request,
      side: 'owner',
      fetch: () async {
        fetches++;
        entered.complete();
        await release.future;
        return null;
      },
    );
    await entered.future;
    final history = reconcileAddAutoOwnerHistory(
      store: store,
      keys: keys,
      fetch: (request) async {
        fetches++;
        await release.future;
        return {
          'type': 'add_auto_read_pending',
          'request_id': request['body']['request_id'],
        };
      },
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    release.complete();
    await Future.wait([live, history]);
    expect(fetches, 1);
    expect((await store.readSnapshot())['addAuto'], {'group': 'ff' * 16});
  });

  test('pending owner evidence schedules exact queued retrieval', () async {
    final o = owner(
      (_, _, _) async => {'authorization': null},
      automatic: true,
    );
    await published(o);
    await o.start();
    expect(logs.join(), contains('queued_read_scheduled'));
    expect(logs.join(), contains('pollIntervalMs=250'));
  });

  test(
    'approved owner holds one HTTP observation across recovery wakes',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      final o = owner((_, _, _) async => fail('approval already acknowledged'));
      await published(o);
      await o.session.authorize(bootstrap('authorization'), 1);
      await store.transaction((s) async {
        s['addAuto']['approvalAcknowledged'] = true;
      });
      remote.evidence = (request) async {
        if (!entered.isCompleted) entered.complete();
        await release.future;
        return {
          'type': 'add_auto_read_pending',
          'request_id': request['body']['request_id'],
        };
      };
      final reading = o.start();
      await entered.future;
      final checking = o.check();
      try {
        expect(remote.requests, hasLength(1));
        expect(
          remote.requests.single['wait_ms'],
          25000,
          reason: 'terminal delivery must not race six short survivor reads',
        );
      } finally {
        release.complete();
        await Future.wait([reading, checking]);
      }
      expect(logs.join(), contains('event=add_auto.read.ok'));
    },
  );

  for (final expired in [false, true]) {
    for (final forged in [false, true]) {
      test(
        'pushed commit projects without waiting for gateway eligibility, expired=$expired, forged=$forged',
        () async {
          final eligibility = Completer<bool>();
          final o = owner(
            (_, _, _) async =>
                throw StateError('no App request for verified outcome'),
            eligible: () => eligibility.future,
          );
          await published(o);
          await o.session.authorize(bootstrap('authorization'), 1);
          await store.transaction((s) async {
            s['addAuto']['approvalAcknowledged'] = true;
          });
          final next = (v['successor']['body']['devices'] as List).singleWhere(
            (d) => d['id'] == v['requester'],
          );
          final proposalBody = {
            'plan_id': v['start']['body']['plan_id'],
            'binding': store.binding,
            'next_epoch': 2,
            'previous': await TrustedAddAuto.hash(v['predecessor']),
            'endpoint_id': v['requester'],
            'key_id': next['key_id'],
            'enc_key': next['enc_key'],
          };
          final proposalSignature = hex(
            (await keys.sign([
              ...domain('key-proposal'),
              ...canonical(proposalBody),
            ])).bytes,
          );
          await keys.store.transaction((s) async {
            s['staged'] = {
              'seed': base64Encode(List.filled(32, 161)),
              'keyId': next['key_id'],
              'proposal': {
                'body': proposalBody,
                'signature': proposalSignature,
              },
            };
          });
          final request = await o.session.evidenceRequest(1);
          final evidence = await TrustedAddAuto.signMessage('evidence-result', {
            ...copy(v['evidence_result']['body']),
            'request': request['body'],
          }, unhex(v['seeds']['connector']));
          if (forged) evidence['signature'] = '00' * 64;
          await store.transaction((s) async {
            s['addAuto']['notices'] = {
              'evidence': {'body': evidence},
            };
          });
          if (expired) {
            await store.transaction((s) async {
              final slot = s['r7EvidenceReads'][request['body']['device_id']];
              slot['remaining'] = 0;
              slot['pollRemaining'] = 0;
              slot['boot'] = 'expired-fixture';
            });
          }
          final work = o.start();
          try {
            await work.timeout(const Duration(seconds: 1));
            expect(remote.requests, isEmpty);
            expect(logs.join(), contains('state=evidence_push_reused'));
            if (forged) {
              expect(o.view.phase, AddCodePhase.unknown);
              expect(logs.join(), contains('errorCode=invalid_signature'));
              expect(logs.join(), contains('errorRuntimeType=FormatException'));
              expect(
                (await store.readSnapshot())['listHash'],
                await TrustedAddAuto.hash(v['predecessor']),
              );
            } else {
              expect(o.view.phase, AddCodePhase.added);
              expect(logs.join(), contains('event=add_auto.install.ok'));
            }
            if (expired) {
              final slot = (await store
                  .readSnapshot())['r7EvidenceReads'][request['body']['device_id']];
              expect(slot['request'], request);
              expect(slot['remaining'], 0);
              expect(slot['pollRemaining'], 0);
            }
          } finally {
            eligibility.complete(true);
            await work;
          }
        },
      );
    }
  }

  test(
    'owner and runtime survivor share the unresolved endpoint read',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      final requests = <String>[];
      remote.evidence = (request) async {
        requests.add(canonicalString(request));
        if (!entered.isCompleted) entered.complete();
        await release.future;
        return {
          'type': 'add_auto_read_pending',
          'request_id': request['body']['request_id'],
        };
      };
      final o = owner((_, _, _) async => {'authorization': null});
      await published(o);
      await saveAddAutoPlanStart(store, copy(v['start']));
      final work = o.start();
      await entered.future;
      final survivor = TrustedAddAutoSurvivor(
        store: store,
        keys: keys,
        fetch: remote.evidence!,
      );
      final recovery = survivor.reconcile();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      release.complete();
      await Future.wait([work, recovery]);
      expect(requests.length, 1);
      final state = await store.readSnapshot();
      expect(
        state['r7Survivors'][v['start']['body']['plan_id']]['request'],
        state['addAuto']['evidenceRequest'],
      );
    },
  );

  test(
    'persisted authorization wakes an idle owner after the raw socket hint',
    () => runZoned(
      () async {
        final approved = Completer<void>();
        final o = owner((operation, body, _) async {
          if (operation == 'trusted_add_auto_authorization_get') {
            return {'authorization': null};
          }
          expect(operation, 'trusted_add_auto_approve');
          if (!approved.isCompleted) approved.complete();
          return {'approval_hash': await TrustedAddAuto.hash(body)};
        }, automatic: true);
        await published(o);
        await o.start();
        AddCodeDelivery.delivered(
          store.binding,
          v['ticket']['group_id'],
          'raw',
        );
        for (var i = 0; i < 100; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        await store.transaction((s) async {
          s['addAuto']['notices'] = {
            'authorization': {'body': bootstrap('authorization')},
          };
        });
        AddCodeDelivery.authenticated(store.binding, v['ticket']['group_id'], {
          'operation': 'authorization',
        });
        for (var i = 0; i < 100; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(approved.isCompleted, isTrue);
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) =>
            parent.createTimer(
              zone,
              duration == Duration.zero ? duration : const Duration(days: 1),
              callback,
            ),
      ),
    ),
  );
  test(
    'foreground and authorization push survive an outstanding catch-up read',
    () async {
      final entered = Completer<void>(),
          release = Completer<void>(),
          approved = Completer<void>();
      var fetches = 0;
      final o = owner((operation, body, _) async {
        if (operation == 'trusted_add_auto_authorization_get') {
          fetches++;
          entered.complete();
          await release.future;
          return {'authorization': null};
        }
        expect(operation, 'trusted_add_auto_approve');
        if (!approved.isCompleted) approved.complete();
        return {'approval_hash': await TrustedAddAuto.hash(body)};
      }, automatic: true);
      o.setForeground(true);
      await published(o);
      final starting = o.start();
      await entered.future;
      await store.transaction((s) async {
        s['addAuto']['notices'] = {
          'authorization': {'body': bootstrap('authorization')},
        };
      });
      AddCodeDelivery.authenticated(store.binding, v['ticket']['group_id'], {
        'operation': 'authorization',
      });
      await Future<void>.delayed(Duration.zero);
      release.complete();
      await starting;
      await approved.future.timeout(const Duration(seconds: 1));
      expect(
        fetches,
        1,
        reason: 'push cannot trigger another authorization catch-up',
      );
      expect(logs.join(), contains('pollIntervalMs=5000'));
      expect(logs.join(), isNot(contains('pollIntervalMs=25000')));
      expect(logs.join(), contains('phase=approval'));
    },
  );
  for (final reopen in [false, true]) {
    for (final outcome in [
      ('paired', AddCodePhase.added, 'committedEvidence'),
      ('membership_superseded', AddCodePhase.unavailable, 'committedEvidence'),
      ('noncommitted', AddCodePhase.cancelled, 'terminal'),
      ('rejected_commit', AddCodePhase.addedBeforeCancel, 'committedEvidence'),
      (
        'rejection_pending',
        AddCodePhase.addedBeforeCancel,
        'committedEvidence',
      ),
      ('rejection_pending', AddCodePhase.cancelled, 'terminal'),
    ]) {
      test(
        'saved ${outcome.$1}/${outcome.$3} survives expiry, reopen=$reopen',
        () async {
          var time = v['now'] as int;
          final o = owner((operation, _, _) async {
            expect(operation, 'trusted_add_auto_cancel');
            return {};
          }, clock: () => time);
          await published(o);
          if (outcome.$1 == 'rejected_commit') {
            await o.session.authorize(bootstrap('authorization'), 1);
            await o.session.reject(1);
            final request = await o.session.evidenceRequest(1);
            final evidence = await TrustedAddAuto.signMessage(
              'evidence-result',
              {
                ...copy(v['evidence_result']['body']),
                'request': request['body'],
              },
              unhex(v['seeds']['connector']),
            );
            expect(await o.session.evidence(evidence, 1), 'local_rejected');
            expect(
              (await store.readSnapshot())['addAuto']['state'],
              'rejected_commit',
            );
          } else {
            // Persisted verifier outputs, including a subsequent reject which
            // changes the state label but retains the proven outcome.
            await store.transaction((s) async {
              final op = s['addAuto'];
              op['state'] = outcome.$1;
              op[outcome.$3] = copy(
                v[outcome.$3 == 'terminal' ? 'terminal' : 'evidence_result'],
              );
              if (outcome.$2 == AddCodePhase.addedBeforeCancel ||
                  outcome.$1 == 'rejection_pending') {
                op['fence'] = 'user_cancelled';
              }
            });
          }
          if (!reopen) await o.start();
          time = v['creation']['request']['body']['expires'];
          final active = reopen
              ? owner(
                  (_, _, _) async => fail('proven outcome needs no request'),
                  clock: () => time,
                )
              : o;
          if (reopen) await o.close();
          final phases = <AddCodePhase>[];
          active.onChanged = () => phases.add(active.view.phase);
          if (reopen) {
            await active.start();
          } else {
            await active.check();
          }
          expect(phases, [outcome.$2]);
        },
      );
    }
  }
  for (final reopen in [true, false]) {
    for (final observation in [null, 'pending', 'unavailable']) {
      test(
        'expired unapproved offer hides code while $observation, reopen=$reopen',
        () async {
          var time = v['now'] as int;
          final o = owner((operation, _, _) async {
            if (operation == 'trusted_add_auto_authorization_get') {
              return {'authorization': null};
            }
            if (operation == 'trusted_add_auto_cancel') return {};
            fail('unexpected mutation: $operation');
          }, clock: () => time);
          if (observation != null) {
            remote.evidence = (request) async {
              final body = copy(v['evidence_result']['body']);
              for (final field in [
                'acceptance',
                'approval',
                'start',
                'plan',
                'list',
                'receipt',
                'terminal',
                'label',
                'metadata',
                'event',
              ]) {
                body[field] = null;
              }
              body['state'] = observation;
              body['missing_survivors'] = 0;
              body['request'] = request['body'];
              final result = await TrustedAddAuto.signMessage(
                'evidence-result',
                body,
                unhex(v['seeds']['connector']),
              );
              final recipient = await keys.addCodeEvidenceRecipient(
                v['ticket']['group_id'],
                'predecessor',
              );
              final context = await TrustedAddAuto.evidenceHpkeContext(request);
              final sealed = await hpkeSeal(
                recipient.publicKey,
                context['info']!,
                context['aad']!,
                padAddCode(result, 32768),
              );
              return {
                'type': 'add_auto_evidence_result',
                'request_id': request['body']['request_id'],
                'enc': hex(sealed.enc),
                'ciphertext': hex(sealed.ct),
              };
            };
          }
          await published(o);
          await o.start();
          expect(o.view.phase, AddCodePhase.showingCode);
          expect(o.view.code, isNotEmpty);
          time = v['creation']['request']['body']['expires'];
          await store.transaction((s) async {
            for (final slot in (s['r7EvidenceReads'] as Map? ?? {}).values) {
              slot['remaining'] = 0;
              slot['pollRemaining'] = 0;
              slot['boot'] = 'expired-offer-fixture';
            }
          });
          final active = reopen
              ? owner((operation, _, _) async {
                  expect(operation, 'trusted_add_auto_cancel');
                  return {};
                }, clock: () => time)
              : o;
          if (reopen) await o.close();
          final phases = <AddCodePhase>[];
          active.onChanged = () => phases.add(active.view.phase);
          if (reopen) {
            await active.start();
          } else {
            await active.check();
          }
          expect(phases, isNotEmpty);
          expect(phases.first, AddCodePhase.unknown);
          expect(phases, everyElement(AddCodePhase.unknown));
          expect(remote.requests, isNotEmpty);
          expect(active.view.phase, AddCodePhase.unknown);
          expect(active.view.code, isEmpty);
          expect(active.view.isTerminal, false);
          final op = (await store.readSnapshot())['addAuto'];
          expect(op['creationDisabled'], true);
          expect(op['fence'], isNull);
          expect(op['state'], isNot('noncommitted'));
          if (observation != null) {
            expect(op['lastObservation']['body']['state'], observation);
          }
          expect(logs.join(), contains('errorCode=pair_expired'));
          // A later verified refusal replaces the immediate unknown without
          // reviving the expired code. Observe every callback across both.
          final terminal =
              await TrustedAddAuto.signMessage('terminal-receipt', {
                ...copy(v['terminal']['body']),
                'selected_revision': null,
                'pair_id': null,
                'offer_hash': null,
                'transcript_hash': null,
                'plans': <Object?>[],
              }, unhex(v['seeds']['connector']));
          final request = await active.session.evidenceRequest(1);
          final result = await TrustedAddAuto.signMessage('evidence-result', {
            ...copy(v['evidence_result']['body']),
            'request': request['body'],
            'state': 'noncommitted',
            'terminal': terminal,
            for (final field in [
              'acceptance',
              'approval',
              'start',
              'plan',
              'list',
              'receipt',
              'label',
              'metadata',
              'event',
            ])
              field: null,
          }, unhex(v['seeds']['connector']));
          expect(await active.session.evidence(result, 1), 'noncommitted');
          final beforeProof = List<AddCodePhase>.of(phases);
          await active.check();
          expect(phases, [...beforeProof, AddCodePhase.cancelled]);
        },
      );
    }
  }
  for (final reopen in [true, false]) {
    test('owner reconciles a late committed outcome, reopen=$reopen', () async {
      var time = v['now'] as int;
      final o = owner(
        (_, _, _) async => fail('late recovery must not mutate remotely'),
        clock: () => time,
      );
      await published(o);
      await o.session.authorize(bootstrap('authorization'), 1);
      await store.transaction((s) async {
        s['addAuto']['approvalAcknowledged'] = true;
      });
      final next = (v['successor']['body']['devices'] as List).singleWhere(
        (d) => d['id'] == v['requester'],
      );
      final proposalBody = {
        'plan_id': v['start']['body']['plan_id'],
        'binding': store.binding,
        'next_epoch': 2,
        'previous': await TrustedAddAuto.hash(v['predecessor']),
        'endpoint_id': v['requester'],
        'key_id': next['key_id'],
        'enc_key': next['enc_key'],
      };
      final signature = hex(
        (await keys.sign([
          ...domain('key-proposal'),
          ...canonical(proposalBody),
        ])).bytes,
      );
      await keys.store.transaction((s) async {
        s['staged'] = {
          'seed': base64Encode(List.filled(32, 161)),
          'keyId': next['key_id'],
          'proposal': {'body': proposalBody, 'signature': signature},
        };
      });
      if (!reopen) await o.start();
      final phases = <AddCodePhase>[];
      o.onChanged = () => phases.add(o.view.phase);
      time = v['creation']['request']['body']['expires'];
      if (reopen) {
        await o.start();
      } else {
        await o.check();
      }
      expect(o.view.phase, AddCodePhase.unknown);
      expect(o.view.code, isEmpty);
      expect(o.view.isTerminal, false);
      remote.requests.clear();
      remote.evidence = (request) async {
        expect(request['body']['recipient'], 'predecessor');
        expect(request['body']['plan_id'], isNull);
        final result = await TrustedAddAuto.signMessage('evidence-result', {
          ...copy(v['evidence_result']['body']),
          'request': request['body'],
        }, unhex(v['seeds']['connector']));
        final recipient = await keys.addCodeEvidenceRecipient(
          v['ticket']['group_id'],
          'predecessor',
        );
        final context = await TrustedAddAuto.evidenceHpkeContext(request);
        final sealed = await hpkeSeal(
          recipient.publicKey,
          context['info']!,
          context['aad']!,
          padAddCode(result, 32768),
        );
        return {
          'type': 'add_auto_evidence_result',
          'request_id': request['body']['request_id'],
          'enc': hex(sealed.enc),
          'ciphertext': hex(sealed.ct),
        };
      };
      time += 800000;
      // Expire the previous observation cache as on process restart.
      await store.transaction((s) async {
        for (final slot in (s['r7EvidenceReads'] as Map? ?? {}).values) {
          slot['remaining'] = 0;
          slot['pollRemaining'] = 0;
          slot['boot'] = 'late-restart-fixture';
        }
      });
      if (reopen) {
        await o.start();
      } else {
        await o.check();
      }
      expect(remote.requests, hasLength(1));
      expect(phases.first, AddCodePhase.unknown);
      expect(phases.last, AddCodePhase.added);
      expect(
        phases.take(phases.length - 1),
        everyElement(AddCodePhase.unknown),
      );
      expect(o.view.phase, AddCodePhase.added);
      expect(
        (await store.readSnapshot())['listHash'],
        await TrustedAddAuto.hash(v['successor']),
      );
      expect(logs.join(), contains('event=add_auto.install.ok'));
    });
  }
  test(
    'provably unexposed owner creation stays safe beyond evidence retention',
    () async {
      var time = v['now'] as int;
      final o = owner(
        (_, _, _) async => fail('unexposed creation has no remote effect'),
        clock: () => time,
      );
      await o.session.create(copy(v['creation']), v['code'], [
        copy(v['predecessor']),
      ]);
      time += 800000;
      await o.start();
      final op = (await store.readSnapshot())['addAuto'];
      expect(o.view.phase, AddCodePhase.cancelled);
      expect(o.view.isTerminal, true);
      expect(op['localDisposition'], 'unexposed');
      expect(op['code'], isNull);
      expect(logs.join(), contains('errorCode=pair_expired'));
    },
  );
  for (final attempted in [false, true]) {
    test(
      'owner lost creation witness terminalizes safely, attempted=$attempted',
      () async {
        var cancels = 0;
        final o = owner((operation, body, id) async {
          expect(operation, 'trusted_add_auto_cancel');
          cancels++;
          return {'group_id': body['body']['group_id']};
        });
        await keys.retainAddAutoReadKey(v['ticket']['group_id'] as String);
        await o.session.create(copy(v['creation']), v['code'], [
          copy(v['predecessor']),
        ]);
        if (attempted) {
          await store.transaction((s) async {
            s['addAuto']['appIds'] = {'trusted_add_auto_offer': 'ab' * 16};
          });
          remote.evidence = (request) async {
            final terminal =
                await TrustedAddAuto.signMessage('terminal-receipt', {
                  ...copy(v['terminal']['body']),
                  'selected_revision': null,
                  'pair_id': null,
                  'offer_hash': null,
                  'transcript_hash': null,
                  'plans': <Object?>[],
                }, unhex(v['seeds']['connector']));
            final result = await TrustedAddAuto.signMessage('evidence-result', {
              ...copy(v['evidence_result']['body']),
              'request': request['body'],
              'state': 'noncommitted',
              'terminal': terminal,
              for (final key in [
                'acceptance',
                'approval',
                'start',
                'plan',
                'list',
                'receipt',
                'label',
                'metadata',
                'event',
              ])
                key: null,
            }, unhex(v['seeds']['connector']));
            final recipient = await keys.addCodeEvidenceRecipient(
              v['ticket']['group_id'],
              'predecessor',
            );
            final ctx = await TrustedAddAuto.evidenceHpkeContext(request);
            final seal = await hpkeSeal(
              recipient.publicKey,
              ctx['info']!,
              ctx['aad']!,
              padAddCode(result, 8192),
            );
            return {
              'type': 'add_auto_evidence_result',
              'request_id': request['body']['request_id'],
              'enc': hex(seal.enc),
              'ciphertext': hex(seal.ct),
            };
          };
        }
        AddCodeDeadline.invalidateAll();
        await o.start();
        expect(o.view.phase, AddCodePhase.cancelled);
        expect(o.view.isTerminal, true);
        expect(
          (await store.readSnapshot())['addAuto']['state'],
          'noncommitted',
        );
        expect((await store.readSnapshot())['addAuto']['code'], isNull);
        expect(cancels, attempted ? 1 : 0);
        expect(logs.join(), contains('errorCode=pair_expired'));
        expect(logs.join(), isNot(contains(v['code'])));
      },
    );
  }
  test(
    'grouped r6 selection resumes the existing dual-comparison owner',
    () async {
      final r6 = a['grouped_r6_lifecycle'];
      final status = {
        'pair_id': r6['context']['pair_id'],
        'offer_hash': r6['context']['offer_hash'],
        'state': 'joiner_confirmed',
        'proof': r6['pair_proof'],
        'readiness': r6['ready'],
        'comparison': r6['comparison'],
        'approval': null,
        'approval_hash': null,
        'list': null,
        'plan_binding': null,
        'receipt': null,
        'terminal': null,
        'missing_survivors': <Object?>[],
        'plan_id': null,
      };
      final port = _LegacyPort(status);
      final legacy = AddCodeOwner(
        store: store,
        keys: keys,
        journal: store.related(ProtocolRecord.addCodeRejection),
        port: port,
        origin: v['ticket']['origin'],
        now: () => v['now'],
        automatic: false,
      );
      addTearDown(legacy.close);
      final o = owner(
        (op, b, id) async =>
            op == 'trusted_add_status' ? status : {'authorization': null},
        legacy: legacy,
      );
      await published(o);
      await o.start();
      expect(o.view.phase, AddCodePhase.comparing);
      expect(o.view.automatic, false);
      expect(port.approvals, 0);
      expect((await store.readSnapshot())['addCode']['localConsent'], isNull);
      expect((await store.readSnapshot())['addAuto']['approval'], isNull);
      expect(logs.join(), isNot(contains(v['code'])));
      // Restart preserves the same sibling and still requires a human tap.
      await o.close();
      final restoredLegacy = AddCodeOwner(
        store: store,
        keys: keys,
        journal: store.related(ProtocolRecord.addCodeRejection),
        port: port,
        origin: v['ticket']['origin'],
        now: () => v['now'],
        automatic: false,
      );
      addTearDown(restoredLegacy.close);
      final restored = owner(
        (op, b, id) async => {'authorization': null},
        legacy: restoredLegacy,
        eligible: () async => false,
      );
      await restored.start();
      await expectLater(restored.match(), throwsFormatException);
      expect(port.approvals, 0);
      expect(logs.join(), contains('errorCode=upgrade_required'));
      final offer = (await store.readSnapshot())['addCodeOwner']['offer'];
      final invite = offer['body']['invitation'];
      final body = {
        'extension': 'trusted_add_code_v1',
        'revision': 6,
        'binding': store.binding,
        'pair_id': r6['context']['pair_id'],
        'offer_hash': r6['context']['offer_hash'],
        'invitation_hash': await TrustedAddCode.hash(invite),
        'transcript_hash': r6['proven_context']['transcript_hash'],
        'predecessor_epoch': 1,
        'predecessor_hash': await TrustedAddCode.hash(v['predecessor']),
        'plans': <Object?>[],
        'state': 'cancelled',
        'reason': 'user_cancelled',
      };
      final signing = await Ed25519().newKeyPairFromSeed(
        unhex(v['seeds']['connector']),
      );
      try {
        status['terminal'] = {
          'body': body,
          'signature': hex(
            (await Ed25519().sign(
              TrustedAddCode.signaturePayload('terminal-receipt', body),
              keyPair: signing,
            )).bytes,
          ),
        };
      } finally {
        signing.destroy();
      }
      await restored.reject(mismatch: false);
      expect(restored.view.phase, AddCodePhase.cancelled);
      final retired = (await store.readSnapshot())['addAuto'];
      for (final key in ['code', 'bundle', 'put', 'ticket', 'packet']) {
        expect(retired[key], isNull, reason: key);
      }
      expect(retired['state'], 'legacy_terminal');
      await restored.newCode();
      expect((await store.readSnapshot())['addCodeOwner'], isNull);
    },
  );

  test(
    'grouped r6 human approval commits and reconnects after bearer erasure',
    () async {
      final r6 = a['grouped_r6_lifecycle'];
      final status = {
        'pair_id': r6['context']['pair_id'],
        'offer_hash': r6['context']['offer_hash'],
        'state': 'joiner_confirmed',
        'proof': r6['pair_proof'],
        'readiness': r6['ready'],
        'comparison': r6['comparison'],
        'approval': null,
        'approval_hash': null,
        'list': null,
        'plan_binding': null,
        'receipt': null,
        'terminal': null,
        'missing_survivors': <Object?>[],
        'plan_id': null,
      };
      Future<Map<String, dynamic>> signed(
        String kind,
        Map<String, dynamic> body,
      ) async {
        final key = await Ed25519().newKeyPairFromSeed(
          unhex(v['seeds']['connector']),
        );
        try {
          return {
            'body': body,
            'signature': hex(
              (await Ed25519().sign(
                TrustedAddCode.signaturePayload(kind, body),
                keyPair: key,
              )).bytes,
            ),
          };
        } finally {
          key.destroy();
        }
      }

      final port = _LegacyPort(status)
        ..continueAction = (authorize) async {
          await authorize();
          final approval = protocolMap(status['approval']);
          final plan = await signed('plan-binding', {
            ...copy(r6['plan']['body']),
            'approval_hash': await TrustedAddCode.hash(approval),
          });
          final receipt = await signed('commit-receipt', {
            ...copy(r6['receipt']['body']),
            'approval_hash': await TrustedAddCode.hash(approval),
            'plan_binding_hash': await TrustedAddCode.hash(plan),
          });
          final proposal = (r6['proposals'] as List).singleWhere(
            (p) => p['body']['endpoint_id'] == v['requester'],
          );
          await keys.store.transaction(
            (s) async => s['staged'] = {
              'seed': base64Encode(List.filled(32, 161)),
              'keyId': proposal['body']['key_id'],
              'proposal': proposal,
            },
          );
          status.addAll({
            'state': 'committed',
            'plan_binding': plan,
            'receipt': receipt,
            'list': r6['successor'],
            'plan_id': plan['body']['plan_id'],
          });
          return E2eDeviceChange.applied;
        };
      AddCodeOwner legacy() => AddCodeOwner(
        store: store,
        keys: keys,
        journal: store.related(ProtocolRecord.addCodeRejection),
        port: port,
        origin: v['ticket']['origin'],
        now: () => v['now'],
        automatic: false,
      );
      final child = legacy();
      addTearDown(child.close);
      final o = owner(
        (op, b, id) async =>
            op == 'trusted_add_status' ? status : {'authorization': null},
        legacy: child,
      );
      await published(o);
      await o.start();
      expect(o.view.phase, AddCodePhase.comparing);
      expect(port.approvals, 0);
      await o.match();
      expect(port.approvals, 1);
      expect(o.view.phase, AddCodePhase.added);
      expect(o.view.automatic, false);
      final state = await store.readSnapshot();
      expect(state['listHash'], await TrustedAddCode.hash(r6['successor']));
      expect(state['addAuto']['code'], isNull);
      expect(state['addCodeOwner']['offer'], isNull);
      expect((await keys.store.readSnapshot())['staged'], isNull);
      await o.close();
      final reopened = legacy();
      addTearDown(reopened.close);
      final recovery = owner(
        (op, b, id) async => fail('terminal is local'),
        legacy: reopened,
        eligible: () async => false,
      );
      await recovery.start();
      expect(recovery.view.phase, AddCodePhase.added);
      expect(port.approvals, 1);
      expect(logs.join(), isNot(contains(v['code'])));
    },
  );

  test('grouped Match ignores a status failure during eligibility', () async {
    final r6 = a['grouped_r6_lifecycle'];
    final status = {
      'pair_id': r6['context']['pair_id'],
      'offer_hash': r6['context']['offer_hash'],
      'state': 'joiner_confirmed',
      'proof': r6['pair_proof'],
      'readiness': r6['ready'],
      'comparison': r6['comparison'],
      'approval': null,
      'approval_hash': null,
      'list': null,
      'plan_binding': null,
      'receipt': null,
      'terminal': null,
      'missing_survivors': <Object?>[],
      'plan_id': null,
    };
    final port = _LegacyPort(status);
    final legacy = AddCodeOwner(
      store: store,
      keys: keys,
      journal: store.related(ProtocolRecord.addCodeRejection),
      port: port,
      origin: v['ticket']['origin'],
      now: () => v['now'],
      automatic: false,
    );
    addTearDown(legacy.close);
    final entered = Completer<void>();
    final release = Completer<bool>();
    var holdEligibility = false;
    final o = owner(
      (op, b, id) async =>
          op == 'trusted_add_status' ? status : {'authorization': null},
      legacy: legacy,
      eligible: () async {
        if (!holdEligibility) return true;
        holdEligibility = false;
        entered.complete();
        return release.future;
      },
    );
    await published(o);
    await o.start();
    expect(o.view.phase, AddCodePhase.comparing);

    holdEligibility = true;
    final matching = o.match();
    await entered.future;
    try {
      port.failNextStatus = true;
      await legacy.check();
      final unknown = o.view;
      expect(unknown.phase, AddCodePhase.unknown);
      expect(unknown.isTerminal, isFalse);
      final start = logs.length;

      release.complete(true);
      await matching;

      expect(port.approvals, 0);
      expect(
        o.view,
        same(unknown),
        reason: 'grouped Match republished unknown',
      );
      final events = logs.skip(start).join();
      expect(events, isNot(contains('operation=approval state=unavailable')));
      expect(events, contains('operation=approval state=blocked'));
      expect(events, contains('event=add_auto.authorize.ok'));
    } finally {
      if (!release.isCompleted) release.complete(true);
      await matching;
    }

    await legacy.check();
    expect(o.view.phase, AddCodePhase.comparing);
    await o.match();
    expect(port.approvals, 1);
  });

  test('grouped Match ignores eligibility that resolves after close', () async {
    final r6 = a['grouped_r6_lifecycle'];
    final status = {
      'pair_id': r6['context']['pair_id'],
      'offer_hash': r6['context']['offer_hash'],
      'state': 'joiner_confirmed',
      'proof': r6['pair_proof'],
      'readiness': r6['ready'],
      'comparison': r6['comparison'],
      'approval': null,
      'approval_hash': null,
      'list': null,
      'plan_binding': null,
      'receipt': null,
      'terminal': null,
      'missing_survivors': <Object?>[],
      'plan_id': null,
    };
    final port = _LegacyPort(status);
    var storageAccesses = 0;
    var clockReads = 0;
    var notifications = 0;
    var groupedSends = 0;
    final childStore = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: store.binding,
      requireCurrent: () => storageAccesses++,
    );
    final journal = childStore.related(ProtocolRecord.addCodeRejection);
    final legacy = AddCodeOwner(
      store: childStore,
      keys: BindingKeys(childStore.related(ProtocolRecord.authority)),
      journal: journal,
      port: port,
      origin: v['ticket']['origin'],
      now: () => v['now'],
      automatic: false,
    );
    addTearDown(legacy.close);
    final entered = Completer<void>();
    final release = Completer<bool>();
    var holdEligibility = false;
    final o = owner(
      (op, b, id) async {
        groupedSends++;
        return op == 'trusted_add_status' ? status : {'authorization': null};
      },
      legacy: legacy,
      eligible: () async {
        if (!holdEligibility) return true;
        holdEligibility = false;
        entered.complete();
        return release.future;
      },
      clock: () {
        clockReads++;
        return v['now'];
      },
    );
    await published(o);
    await o.start();
    final comparing = o.view;
    expect(comparing.phase, AddCodePhase.comparing);
    expect(comparing.remaining.inMilliseconds, greaterThan(0));
    o.onChanged = () => notifications++;

    holdEligibility = true;
    final matching = o.match();
    await entered.future;
    try {
      await o.close();
      final before = await store.readSnapshot();
      final fence = (await journal.readRecord()).snapshot;
      final accesses = storageAccesses;
      final reads = clockReads;
      final sends = port.protocolSends;
      final wrapperSends = groupedSends;
      final start = logs.length;
      expect(before['addCode']['approval'], isNull);
      expect(before['addCode']['localConsent'], isNull);
      expect(before['addCode']['fence'], isNull);

      release.complete(true);
      await matching;

      expect(port.approvals, 0, reason: 'closed child sent approval');
      expect(storageAccesses, accesses);
      expect(clockReads, reads);
      expect(port.protocolSends, sends);
      expect(groupedSends, wrapperSends);
      expect(notifications, 0);
      expect(o.view, same(comparing));
      expect(await store.readSnapshot(), before);
      expect((await journal.readRecord()).snapshot, fence);
      final childEvents = logs
          .skip(start)
          .where((line) => line.contains('event=api.add_code.'));
      expect(childEvents, hasLength(1));
      expect(
        childEvents.single,
        allOf(
          contains('event=api.add_code.observed'),
          contains('operation=approval state=blocked'),
          contains('side=owner'),
        ),
      );
    } finally {
      if (!release.isCompleted) release.complete(true);
      await matching;
    }
  });

  test(
    'grouped r6 membership continuation cannot authorize after capability loss',
    () async {
      final r6 = a['grouped_r6_lifecycle'];
      final status = {
        'pair_id': r6['context']['pair_id'],
        'offer_hash': r6['context']['offer_hash'],
        'state': 'joiner_confirmed',
        'proof': r6['pair_proof'],
        'readiness': r6['ready'],
        'comparison': r6['comparison'],
        'approval': null,
        'approval_hash': null,
        'list': null,
        'plan_binding': null,
        'receipt': null,
        'terminal': null,
        'missing_survivors': <Object?>[],
        'plan_id': null,
      };
      final entered = Completer<void>();
      final release = Completer<void>();
      var authorized = false;
      final port = _LegacyPort(status)
        ..continueAction = (authorize) async {
          entered.complete();
          await release.future;
          await authorize();
          authorized = true;
          return E2eDeviceChange.pending;
        };
      final legacy = AddCodeOwner(
        store: store,
        keys: keys,
        journal: store.related(ProtocolRecord.addCodeRejection),
        port: port,
        origin: v['ticket']['origin'],
        now: () => v['now'],
        automatic: false,
      );
      addTearDown(legacy.close);
      final o = owner(
        (op, b, id) async =>
            op == 'trusted_add_status' ? status : {'authorization': null},
        legacy: legacy,
      );
      await published(o);
      await o.start();
      final matching = o.match();
      await entered.future;
      await o.session.disableCreation();
      release.complete();
      await matching;
      expect(authorized, false);
      expect(logs.join(), contains('errorCode=upgrade_required'));
      expect(o.view.phase, AddCodePhase.unknown);
    },
  );

  test(
    'grouped r6 staging cannot recreate a key after capability loss',
    () async {
      final r6 = a['grouped_r6_lifecycle'];
      final group = v['ticket']['group_id'] as String;
      final planId = r6['plan']['body']['plan_id'] as String;
      await store.transaction((s) async {
        s['addAuto'] = {'group': group, 'generation': 1, 'intent': 1};
        s['addCodeOwner'] = {
          'group_id': group,
          'offer': bootstrap('offer_bundle')['r6_offer'],
        };
        s['addCodeSurvivors'] = {
          planId: {'binding': r6['plan'], 'state': 'staging'},
        };
      });
      final before = await keys.store.readSnapshot();
      store.disableAddAutoCreation();
      final state = await store.readSnapshot();
      await expectLater(
        keys.proposeRotation(
          planId,
          2,
          state['listHash'] as String,
          requireLive: () {
            requireAddAutoStaging(store, state, planId, enabled: true);
          },
        ),
        throwsFormatException,
      );
      expect((await keys.store.readSnapshot())['staged'], before['staged']);
    },
  );

  test(
    'R04 initial r7 add, two chats, verified leave and fresh code within 60 seconds',
    () async {
      final f = await runtimeTestFixture(reset: false);
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      final sequence = <String>[];
      final elapsed = Stopwatch()..start();
      final frozen = protocolMap(
        jsonDecode(File('protocol/vectors/e2e-v1.json').readAsStringSync()),
      );
      final self = (v['predecessor']['body']['devices'] as List).singleWhere(
        (d) => d['id'] == v['requester'],
      );
      final ownSeed = (frozen['keys']['devices'] as List).singleWhere(
        (d) => d['id'] == self['id'],
      );
      await keys.store.transaction((s) async {
        s['encryption'] = base64Encode(unhex(ownSeed['enc_seed']));
      });
      final nextSelf = (v['successor']['body']['devices'] as List).singleWhere(
        (d) => d['id'] == self['id'],
      );
      final id = v['start']['body']['plan_id'] as String;
      final previous = await TrustedAddAuto.hash(v['predecessor']);
      final proposalBody = {
        'plan_id': id,
        'binding': store.binding,
        'next_epoch': 2,
        'previous': previous,
        'endpoint_id': self['id'],
        'key_id': nextSelf['key_id'],
        'enc_key': nextSelf['enc_key'],
      };
      final ownProposal = {
        'body': proposalBody,
        'signature': hex(
          (await keys.sign([
            ...domain('key-proposal'),
            ...canonical(proposalBody),
          ])).bytes,
        ),
      };
      await keys.store.transaction(
        (s) async => s['staged'] = {
          'seed': base64Encode(List.filled(32, 161)),
          'keyId': nextSelf['key_id'],
          'proposal': ownProposal,
        },
      );
      final proposals = <Map<String, dynamic>>[];
      for (final member in [
        v['predecessor']['body']['connector'],
        ...v['predecessor']['body']['devices'],
      ]) {
        final next = [
          v['successor']['body']['connector'],
          ...v['successor']['body']['devices'],
        ].singleWhere((d) => d['id'] == member['id']);
        final body = {
          ...proposalBody,
          'endpoint_id': member['id'],
          'key_id': next['key_id'],
          'enc_key': next['enc_key'],
        };
        final seed = member['id'] == v['predecessor']['body']['connector']['id']
            ? v['seeds']['connector']
            : (frozen['keys']['devices'] as List).singleWhere(
                (d) => d['id'] == member['id'],
              )['sign_seed'];
        final pair = await Ed25519().newKeyPairFromSeed(unhex(seed));
        try {
          proposals.add({
            'body': body,
            'signature': hex(
              (await Ed25519().sign([
                ...domain('key-proposal'),
                ...canonical(body),
              ], keyPair: pair)).bytes,
            ),
          });
        } finally {
          pair.destroy();
        }
      }
      Map<String, dynamic>? plan;
      final calls = <String>[];
      final port = _MembershipPort((operation, body) async {
        calls.add(operation);
        if (operation == 'membership_prepare') {
          plan = {
            'clientActionId': body['clientActionId'],
            'plan_id': id,
            'previous': previous,
            'next_epoch': 2,
            'added': v['device'],
            'remove': <Object?>[],
            'proposals': <Object?>[],
            'candidate_hash': null,
          };
          return copy(plan);
        }
        expect(operation, 'key_proposal');
        expect(body['proposal'], ownProposal);
        return {...plan!, 'proposals': proposals};
      });
      var committed = false;
      final commitDone = Completer<void>();
      final devices = HermesE2eDevices(
        store: store,
        keys: keys,
        gateway: () async => port,
        addAutoEnabled: true,
        commitAndReconnect: (body) async {
          expect(body['plan_id'], id);
          expect(body['list'], v['successor']);
          committed = true;
          commitDone.complete();
        },
      );
      remote.evidence = (request) async {
        if (!committed) {
          return {
            'type': 'add_auto_read_pending',
            'request_id': request['body']['request_id'],
          };
        }
        final body = copy(v['evidence_result']['body'])
          ..['request'] = request['body'];
        final result = await TrustedAddAuto.signMessage(
          'evidence-result',
          body,
          unhex(v['seeds']['connector']),
        );
        final recipient = await keys.addCodeEvidenceRecipient(
          v['ticket']['group_id'],
          'predecessor',
        );
        final context = await TrustedAddAuto.evidenceHpkeContext(request);
        final sealed = await hpkeSeal(
          recipient.publicKey,
          context['info']!,
          context['aad']!,
          padAddCode(result, 32768),
        );
        return {
          'type': 'add_auto_evidence_result',
          'request_id': request['body']['request_id'],
          'enc': hex(sealed.enc),
          'ciphertext': hex(sealed.ct),
        };
      };
      final o = TrustedAddAutoOwner(
        store: store,
        keys: keys,
        relay: relay,
        eligible: () async => true,
        history: () async => [copy(v['predecessor'])],
        request: (operation, body, requestId) async {
          if (operation == 'trusted_add_auto_authorization_get') {
            return {'authorization': bootstrap('authorization')};
          }
          expect(operation, 'trusted_add_auto_approve');
          expect(body, v['approval']);
          await saveAddAutoPlanStart(store, copy(v['start']));
          await store.transaction((s) async {
            s['r7Negotiated'] = {'list_hash': s['listHash']};
            s['addAuto']['notices'] = {
              'plan_start': {'body': v['start']},
            };
          });
          return {'approval_hash': await TrustedAddAuto.hash(body)};
        },
        frame: (_) async => throw StateError('already published'),
        rotate: (pair, device, authorize) async =>
            devices.addCode(pair, device, authorize),
        now: () => v['now'],
        automatic: false,
        deadlineNamespace: 'workflow$run',
      );
      actors.add(o);
      await published(o);
      await o.start();
      await commitDone.future.timeout(const Duration(seconds: 3));
      await o.check();
      expect(
        o.view.phase,
        AddCodePhase.added,
        reason: logs.where((l) => l.contains('blocked')).join('\n'),
      );
      expect(o.view.verifiedDeviceName, v['label']['body']['name']);
      expect(o.view.automatic, true);
      expect(calls, ['membership_prepare', 'key_proposal']);
      expect(
        (await store.readSnapshot())['listHash'],
        await TrustedAddAuto.hash(v['successor']),
      );
      expect((await keys.publicDevice())['key_id'], nextSelf['key_id']);
      expect((await keys.store.readSnapshot())['staged'], isNull);
      sequence.add('added');
      await store.transaction((s) async {
        // Simulate a runtime whose survivor installation/cache write was lost;
        // the foreground's committed receipt must not mask the injected read.
        s['r7Survivors'][id]['state'] = 'staging';
        s['r7Survivors'][id].remove('evidence');
        s['r7EvidenceReads'][v['requester']].remove('evidence');
      });

      Future<ProtocolClient> connectorAt(
        Map<String, dynamic> list,
        int seed,
      ) async {
        final old = f.mailbox.connector;
        await old.installList(list, list['body']['owner_key']);
        return ProtocolClient(
          store: old.store,
          endpoint: old.endpoint,
          recipientKey: await HpkeRecipient.fromSeed(List.filled(32, seed)),
          sign: old.sign,
          validatePayload: (_, _) {},
        );
      }

      f.mailbox.connector = await connectorAt(copy(v['successor']), 160);
      f.mailbox.envelopes.clear();
      f.mailbox.frames.clear();
      f.mailbox.echoActions = false;
      await f.mailbox.reply('device_scope', {
        'endpoint': v['requester'],
        'scope': mailboxScope,
      });
      HermesMailboxSession mailbox = f.mailbox;
      var historicalRefusal = false;
      var reads = 0;
      HermesE2eRuntime runtimeForCurrentMember() => HermesE2eRuntime(
        identity: const LocalDataIdentity.guest(),
        repository: f.runtime.repository,
        requireCurrent: () {},
        connect:
            ({
              required url,
              required binding,
              required endpoint,
              required sign,
              required epoch,
              required routing,
              pairId,
              now,
            }) async => mailbox,
        addAutoEvidence: (_, _, request) async {
          reads++;
          if (historicalRefusal) {
            throw const FormatException('request_in_flight');
          }
          return {
            'type': 'add_auto_read_pending',
            'request_id': request['body']['request_id'],
          };
        },
      );
      var runtime = runtimeForCurrentMember();
      addTearDown(() async => runtime.close());
      await runtime.start(runtimeTestRoutes);
      final actor = await runtime.gateway(store.binding);
      for (var chat = 0; chat < 2; chat++) {
        final reply = await actor.request('actions', {
          'type': 'send_text',
          'channelId': mailboxRoot,
          'conversationId': mailboxRoot,
          'clientMessageId': chat == 0 ? mailboxRoot : mailboxGeneration,
          'text': 'synthetic-private-chat',
        });
        expect(reply['type'], 'message_accepted');
        sequence.add('chat_ack');
      }
      final caps = Provider<Future<Set<String>>>(
        (ref) => freshAddCodeConnectorCapabilities(ref, store.binding),
      );
      final container = ProviderContainer(
        overrides: [
          addCodeConnectorCapabilitiesProvider(store.binding).overrideWith((
            ref,
          ) async {
            await (await runtime.gateway(
              store.binding,
            )).request('protocol', {'maxVersion': 3, 'accept': <String>[]});
            await store.transaction((s) async {
              s['r7Negotiated'] = {'list_hash': s['listHash']};
            });
            sequence.add(
              'capability_${(await store.readSnapshot())['list']['body']['epoch']}',
            );
            return {trustedAddAutoCapability};
          }),
        ],
      );
      addTearDown(container.dispose);
      final keep = container.listen(
        addCodeConnectorCapabilitiesProvider(store.binding),
        (_, _) {},
      );
      addTearDown(keep.close);
      await container.read(
        addCodeConnectorCapabilitiesProvider(store.binding).future,
      );
      var first = true;
      final freshPublication = ReaddPublication(
        bootstrap('offer_bundle'),
        unhex(v['seeds']['connector']),
        store,
      );
      final dispatch = TrustedAddAutoDispatch(
        legacy: _NoLegacyReadd(),
        owner: true,
        savedAuto: () async => (await store.readSnapshot())['addAuto'] != null,
        savedLegacy: () async => false,
        available: () async =>
            (await container.refresh(caps)).contains(trustedAddAutoCapability),
        makeAuto: () {
          if (first) {
            first = false;
            return o;
          }
          final next = TrustedAddAutoOwner(
            store: store,
            keys: keys,
            relay: relay,
            eligible: () async {
              final s = await store.readSnapshot();
              return s['r7Negotiated']?['list_hash'] == s['listHash'];
            },
            history: () async => (await store.readSnapshot())['r7VerifiedLists']
                .map<Map<String, dynamic>>(protocolMap)
                .toList(),
            request: (operation, body, _) async =>
                operation == 'trusted_add_auto_offer'
                ? freshPublication.offer(body)
                : {'authorization': null},
            frame: freshPublication.stored,
            rotate: (_, _, _) async {},
            now: () => v['now'],
            automatic: false,
            deadlineNamespace: 'readd$run',
          );
          actors.add(next);
          return next;
        },
      );
      addTearDown(dispatch.close);
      await dispatch.start();
      await runtime.close();
      final leave = copy(v['successor']);
      leave['body'].addAll({
        'epoch': 3,
        'previous': await TrustedAddAuto.hash(v['successor']),
      });
      leave['body']['devices'].removeWhere((d) => d['id'] == v['device']['id']);
      final members = [leave['body']['connector'], ...leave['body']['devices']];
      for (var i = 0; i < members.length; i++) {
        members[i]['key_id'] = (180 + i).toRadixString(16) * 16;
        final recipient = await HpkeRecipient.fromSeed(
          List.filled(32, 170 + i),
        );
        members[i]['enc_key'] = hex(recipient.publicKey);
      }
      leave['signature'] = hex(
        (await keys.sign([
          ...domain('device-list'),
          ...canonical({'body': leave['body'], 'signer': 'owner'}),
        ], owner: true)).bytes,
      );
      await store.transaction((s) async {
        await pinDeviceList(s, leave, s['owner']);
        s['r7VerifiedLists'] = [
          copy(v['predecessor']),
          copy(v['successor']),
          leave,
        ];
        // Make an already admitted historical read observable during reopening.
        s['r7EvidenceBudgets'].remove(v['requester']);
        s['addAuto']['statusReads'] = 0;
        s['r7Survivors'][id].remove('statusReadBudget');
        s['r7Survivors'][id]['statusReads'] = 0;
      });
      final ownIndex = members.indexWhere((d) => d['id'] == v['requester']);
      await keys.store.transaction((s) async {
        s['encryption'] = base64Encode(List.filled(32, 170 + ownIndex));
        s['keyId'] = members[ownIndex]['key_id'];
      });
      final connector = await connectorAt(leave, 170);
      final reopened = RuntimeTestMailbox(connector)..echoActions = false;
      mailbox = reopened;
      await reopened.reply('device_scope', {
        'endpoint': v['requester'],
        'scope': mailboxScope,
      });
      historicalRefusal = true;
      runtime = runtimeForCurrentMember();
      await runtime.updateRoutes(runtimeTestRoutes);
      sequence.add('leave_verified');
      remote.evidence = (request) async => {
        'type': 'add_auto_read_pending',
        'request_id': request['body']['request_id'],
      };
      await dispatch.newCode();
      expect(
        dispatch.view.phase,
        AddCodePhase.showingCode,
        reason: logs.where((l) => l.contains('blocked')).join('\n'),
      );
      expect(dispatch.view.automatic, true);
      expect(dispatch.view.code, isNotEmpty);
      expect(elapsed.elapsed, lessThan(const Duration(seconds: 60)));
      sequence.add('fresh_code');
      expect(sequence, [
        'added',
        'chat_ack',
        'chat_ack',
        'capability_2',
        'leave_verified',
        'capability_3',
        'fresh_code',
      ]);
      expect(reads, greaterThan(1));
      final historicalRequest = (await store
          .readSnapshot())['r7Survivors'][id]['request'];
      final historical = await TrustedAddAuto.signMessage('evidence-result', {
        ...copy(v['evidence_result']['body']),
        'request': historicalRequest['body'],
      }, unhex(v['seeds']['connector']));
      await TrustedAddAutoSurvivor(
        store: store,
        keys: keys,
        fetch: (_) async => fail('saved delivery needs no read'),
      ).apply(id, historical);
      expect(
        (await store.readSnapshot())['r7Survivors'][id]['state'],
        'committed',
      );
      expect((await store.readSnapshot())['list']['body']['epoch'], 3);
      expect(logs.join(), contains('errorCode=request_in_flight'));
      expect(logs.join(), isNot(contains('synthetic-private-chat')));
    },
  );
  test(
    'lost approval reply replays exact signature and action after owner restart',
    () async {
      final requests = <String>[];
      final bodies = <String>[];
      Future<Map<String, dynamic>> request(
        String op,
        Map<String, dynamic> b,
        String id,
      ) async {
        if (op == 'trusted_add_auto_authorization_get') {
          return {'authorization': bootstrap('authorization')};
        }
        if (op == 'trusted_add_auto_approve') {
          requests.add(id);
          bodies.add(canonicalString(b));
          if (requests.length == 1) throw TimeoutException('delivery_unknown');
          return {'approval_hash': hex(await sha256(canonical(b)))};
        }
        throw StateError(op);
      }

      final first = owner(request);
      await published(first);
      await first.start();
      expect(first.view.phase, AddCodePhase.unknown);
      await first.close();
      await owner(request).start();
      expect(requests, hasLength(2));
      expect(requests[0], requests[1]);
      expect(bodies[0], bodies[1]);
      expect(logs.join(), contains('event=add_auto.read.timed_out'));
    },
  );
  test(
    'observed null authorization uses a fresh observation ID, unknown keeps ID',
    () async {
      final ids = <String>[];
      final o = owner((op, b, id) async {
        if (op == 'trusted_add_auto_authorization_get') {
          ids.add(id);
          return {'authorization': null};
        }
        throw StateError(op);
      });
      await published(o);
      await o.start();
      await o.check();
      expect(ids, hasLength(2));
      expect(ids[0], isNot(ids[1]));
    },
  );
  test('owner rejects synchronously while eligibility is awaiting', () async {
    final gate = Completer<bool>();
    var checks = 0, approvals = 0;
    final o = owner(
      (op, b, id) async {
        if (op == 'trusted_add_auto_authorization_get') {
          return {'authorization': bootstrap('authorization')};
        }
        if (op == 'trusted_add_auto_approve') approvals++;
        return {'approval_hash': hex(await sha256(canonical(b)))};
      },
      eligible: () async {
        checks++;
        if (checks == 1) return gate.future;
        return true;
      },
    );
    await published(o);
    final run = o.start();
    while (checks == 0) {
      await Future<void>.delayed(Duration.zero);
    }
    final rejected = o.reject(mismatch: false);
    gate.complete(true);
    await Future.wait([run, rejected]);
    expect(approvals, 0);
    expect((await store.readSnapshot())['addAuto']['fence'], isNotNull);
    expect(logs.join(), contains('errorCode=intent_invalidated'));
  });
  test(
    'global joiner rejection survives transfer to a different store handle',
    () async {
      await store.transaction((s) async {
        s['addAuto'] = {
          'group': v['ticket']['group_id'],
          'owner': false,
          'state': 'paired',
          'generation': 1,
          'intent': 1,
          'fence': null,
        };
        s['addAutoContentBlocked'] = false;
      });
      final local = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-add-code-local',
        requireCurrent: () {},
      );
      await local.transaction((s) async {
        s['r7Joining'] = {
          'group': v['ticket']['group_id'],
          'rejection': 'user_cancelled',
        };
      });
      await expectLater(
        store.requireAddCodeAdmission(await store.readSnapshot()),
        throwsFormatException,
      );
    },
  );
  test(
    'capability loss blocks new approval without turning it into user rejection',
    () async {
      final o = owner(
        (op, b, id) async => throw StateError('no new App mutation'),
        eligible: () async => false,
      );
      await published(o);
      await o.start();
      final saved = (await store.readSnapshot())['addAuto'];
      expect(saved['creationDisabled'], true);
      expect(saved['fence'], isNull);
      expect(saved['intent'], 1);
      expect(saved['approval'], isNull);
    },
  );
  test(
    'a staging continuation rechecks authority after signing before saving keys',
    () async {
      var checks = 0;
      await expectLater(
        keys.proposeRotation(
          'aa' * 16,
          2,
          (await store.readSnapshot())['listHash'],
          requireLive: () {
            if (++checks == 2) protocolFail('upgrade_required');
          },
        ),
        throwsFormatException,
      );
      expect(checks, 2);
      expect((await keys.store.readSnapshot())['staged'], isNull);
    },
  );
  test(
    'embedded start precedes staging, mismatches cannot stage keys',
    () async {
      await store.transaction((s) async {
        s['r7Negotiated'] = {'list_hash': s['listHash']};
      });
      final p = {
        'plan_id': v['start']['body']['plan_id'],
        'previous': hex(await sha256(canonical(v['predecessor']))),
        'next_epoch': 2,
        'added': v['device'],
        'remove': <Object?>[],
      };
      p['add_auto_start'] = copy(v['start']);
      expect(await saveAddAutoSurvivorPlan(store, p, enabled: true), true);
      expect((await keys.store.readSnapshot())['staged'], isNull);
      await saveAddAutoPlanStart(store, copy(v['start']));
      final bad = copy(p)..['added'] = null;
      await expectLater(
        saveAddAutoSurvivorPlan(store, bad, enabled: true),
        throwsFormatException,
      );
      expect(await saveAddAutoSurvivorPlan(store, p, enabled: true), true);
      expect(logs.join(), contains('event=add_auto.plan.blocked'));
      // A queued plan can resume after rollback removed current-head permission.
      await store.transaction((s) async {
        s.remove('r7Negotiated');
        s['r7Survivors'][p['plan_id']]['state'] = 'terminal';
      });
      expect(await saveAddAutoSurvivorPlan(store, p, enabled: true), false);
      await store.transaction((s) async {
        s['r7Survivors'][p['plan_id']]['state'] = 'announced';
        s['addAuto'] = {
          'group': v['start']['body']['group_id'],
          'generation': 1,
          'intent': 1,
        };
      });
      store.disableAddAutoCreation();
      await expectLater(
        saveAddAutoSurvivorPlan(store, p, enabled: true),
        throwsFormatException,
      );
      expect((await keys.store.readSnapshot())['staged'], isNull);
    },
  );
}

class _NoLegacyReadd extends Fake implements AddCodeActions {
  @override
  AddCodeView get view => const AddCodeView(AddCodePhase.entering);
  @override
  set onChanged(void Function() callback) {}
  @override
  Future<void> start() async =>
      fail('fresh r7-capable membership must not select r6');
  @override
  Future<void> close() async {}
}

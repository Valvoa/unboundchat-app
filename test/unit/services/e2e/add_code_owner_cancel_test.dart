// SPDX-License-Identifier: MIT
import '../../../support/e2e_controller_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/features/e2e/data/add_code_provider.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_page.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/e2e/add_code_deadline.dart';
import 'package:unboundchat/services/e2e/add_code_owner.dart';
import 'package:unboundchat/services/e2e/add_code_refresh.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final vectors = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-code-v1.json').readAsStringSync(),
    ),
  );
  late SecureProtocolStore store;
  late BindingKeys keys;
  late _OwnerPort port;
  late AddCodeOwner owner;
  late AddCodeController controller;
  late E2eControllerFixture<AddCodeController, AddCodeState> controllerFixture;
  late List<String> logs;
  late int now, elapsed;

  SecureProtocolStore storage(ProtocolRecord record) => SecureProtocolStore(
    identity: const LocalDataIdentity.guest(),
    binding: vectors['predecessor']['body']['binding'],
    record: record,
    requireCurrent: () {},
  );

  void open({bool automatic = false}) {
    owner = AddCodeOwner(
      store: store,
      keys: keys,
      journal: storage(ProtocolRecord.addCodeRejection),
      port: port,
      origin: 'https://mailbox.example',
      now: () => now,
      monotonicNow: () => elapsed,
      automatic: automatic,
    );
    controllerFixture = E2eControllerFixture<AddCodeController, AddCodeState>(
      () => AddCodeController((ref) => owner),
      provider: addCodeControllerProvider('gw-owner'),
    );
    controller = controllerFixture.notifier;
  }

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.marko.unboundchat/screen_awake'),
          (_) async => null,
        );
    FlutterSecureStorage.setMockInitialValues({});
    AddCodeDeadline.invalidateAll();
    logs = [];
    now = vectors['now'];
    elapsed = 0;
    AppLogger.instance.installSessionSink(logs.add);
    store = storage(ProtocolRecord.state);
    keys = BindingKeys(storage(ProtocolRecord.authority));
    await keys.create(owner: true);
    await keys.store.transaction((s) async {
      s['ownerSeed'] = base64Encode(unhex(vectors['seeds']['owner']));
    });
    await store.transaction((s) async {
      await pinDeviceList(
        s,
        protocolMap(vectors['predecessor']),
        vectors['predecessor']['body']['owner_key'],
      );
      s['mailbox'] = {'url': 'wss://mailbox.example/e2e/v1'};
    });
    port = _OwnerPort(vectors);
    open();
  });

  tearDown(() async {
    await owner.close();
    controllerFixture.container.dispose();
    AddCodeDeadline.invalidateAll();
    AppLogger.instance.clearSessionSink();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.marko.unboundchat/screen_awake'),
          null,
        );
  });

  test('verified owner offer expiry has a distinct end reason', () async {
    await controller.start();
    await port.endOffer(state: 'expired', reason: 'pair_expired');
    await controller.check();
    expect(controller.view.phase, AddCodePhase.cancelled);
    expect(controller.view.endReason, AddCodeEndReason.ownerExpired);
    expect(controller.view.isTerminal, isTrue);
    expect(controller.view.code, isEmpty);
  });

  for (final reason in ['user_cancelled', 'sas_mismatch']) {
    test('verified peer $reason has a peer end reason', () async {
      await controller.start();
      await port.endOffer(state: 'cancelled', reason: reason);
      await controller.check();
      expect(controller.view.phase, AddCodePhase.cancelled);
      expect(controller.view.endReason, AddCodeEndReason.peerEnded);
      expect(controller.localCancelRequested, isFalse);
      expect(controller.view.code, isEmpty);
    });
  }

  for (final (state, reason, expected) in [
    ('expired', 'pair_expired', AddCodeEndReason.ownerExpired),
    ('cancelled', 'user_cancelled', AddCodeEndReason.peerEnded),
    ('cancelled', 'sas_mismatch', AddCodeEndReason.peerEnded),
  ]) {
    for (final observed in [false, true]) {
      test(
        'restored $reason retains verified reason (saved=$observed)',
        () async {
          await controller.start();
          await port.endOffer(state: state, reason: reason);
          if (observed) await controller.check();
          await owner.close();
          controllerFixture.container.dispose();
          AddCodeDeadline.invalidateAll();
          open();
          await controller.start();
          expect(controller.view.phase, AddCodePhase.cancelled);
          expect(controller.view.endReason, expected);
          expect(controller.view.code, isEmpty);
          expect(controller.view.sas, isEmpty);
          expect(controller.localCancelRequested, isFalse);
          expect(
            logs.join(),
            contains(
              expected == AddCodeEndReason.ownerExpired
                  ? 'state=owner_expired'
                  : 'state=peer_ended',
            ),
          );
        },
      );
    }
  }

  test('delayed peer cancellation is not relabelled as expiry', () async {
    await controller.start();
    await port.endOffer(state: 'cancelled', reason: 'user_cancelled');
    now += 600001;
    elapsed += 600001;
    await controller.check();
    expect(controller.view.endReason, AddCodeEndReason.peerEnded);
  });

  test('elapsed owner deadline uses the verified expiry result', () async {
    await controller.start();
    await port.endOffer(state: 'expired', reason: 'pair_expired');
    now += 600001;
    elapsed += 600001;
    await controller.check();
    expect(controller.view.phase, AddCodePhase.cancelled);
    expect(controller.view.endReason, AddCodeEndReason.ownerExpired);
    expect(logs.join(), contains('state=owner_expired'));
  });

  for (final reason in ['pair_expired', 'user_cancelled']) {
    test('unverified $reason stays unknown, including after restore', () async {
      await controller.start();
      await port.endOffer(
        state: reason == 'pair_expired' ? 'expired' : 'cancelled',
        reason: reason,
      );
      port.terminals.values.single['signature'] = '00' * 64;
      await controller.check();
      expect(controller.view.phase, AddCodePhase.unknown);
      expect(controller.view.endReason, isNull);
      expect(controller.view.isTerminal, isFalse);
      await owner.close();
      controllerFixture.container.dispose();
      AddCodeDeadline.invalidateAll();
      open();
      await controller.start();
      expect(controller.view.phase, AddCodePhase.unknown);
      expect(controller.view.endReason, isNull);
      expect(controller.view.isTerminal, isFalse);
      expect(logs.join(), contains('reason=invalid_signature'));
    });
  }

  test(
    'deadline without terminal evidence stays unknown after restore',
    () async {
      await controller.start();
      port.omitTerminal = true;
      now += 600001;
      elapsed += 600001;
      await controller.check();
      expect(controller.view.phase, AddCodePhase.unknown);
      expect(controller.view.endReason, isNull);
      expect(controller.view.isTerminal, isFalse);
      expect(controller.view.outcome, AddCodeOutcome.timedOut);
      await owner.close();
      controllerFixture.container.dispose();
      AddCodeDeadline.invalidateAll();
      open();
      await controller.start();
      expect(controller.view.phase, AddCodePhase.unknown);
      expect(controller.view.endReason, isNull);
      expect(controller.view.isTerminal, isFalse);
      expect(logs.join(), contains('errorCode=e2e_pair_unknown'));
    },
  );

  Future<void> mountOwner(
    WidgetTester tester, {
    bool route = false,
    NavigatorObserver? observer,
  }) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: controllerFixture.container,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          navigatorObservers: [?observer],
          initialRoute: route ? '/add' : '/',
          routes: {
            '/': (_) => route
                ? const Scaffold()
                : const AddCodePage(binding: 'gw-owner'),
            '/add': (_) => const AddCodePage(binding: 'gw-owner'),
          },
        ),
      ),
    );
    // Signing uses real asynchronous crypto while the widget clock is paused.
    await tester.runAsync(() async {
      if (!controller.busy) return;
      final done = Completer<void>();
      void ready() {
        if (!controller.busy && !done.isCompleted) done.complete();
      }

      final subscription = controllerFixture.listen((_, _) => ready());
      try {
        await done.future;
      } finally {
        subscription.close();
      }
    });
    await tester.pumpAndSettle();
  }

  testWidgets('back pops while one remote cancel never answers', (
    tester,
  ) async {
    final observer = _Navigation();
    await mountOwner(tester, route: true, observer: observer);
    port.heldCancel = Completer<Map<String, dynamic>>();
    try {
      await tester.pageBack();
      // Real crypto/storage must reach the port before driving widget time.
      // This generous timeout only guards a stuck fixture, not navigation speed.
      await tester.runAsync(
        () => port.cancelStarted.future.timeout(const Duration(seconds: 10)),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pump();
      expect(observer.pops, 1);
      // Navigation must finish before the remote reply is released in finally.
      expect(port.heldCancel!.isCompleted, isFalse);
      expect(controller.view.localRejectionDurable, isTrue);
      expect(controller.localCancelRequested, isTrue);
      final saved = (await store.readSnapshot())['addCodeOwner'];
      expect(saved['rejection'], 'user_cancelled');
      expect(saved['code'], isNull);
      expect(saved['ticket'], isNull);
      expect(saved['record'], isNull);
      expect(port.cancelRequests, 1);
      expect(controller.view.phase, isNot(AddCodePhase.cancelled));
    } finally {
      port.heldCancel!.completeError(
        TimeoutException('fixture_cancel_unknown'),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
  });

  for (final expired in [false, true]) {
    test('lost cancel reply reconciles on return expired=$expired', () async {
      await controller.start();
      port.loseCancel = true;
      await controller.reject(mismatch: false);
      expect(controller.view.localRejectionDurable, isTrue);
      expect(controller.view.isTerminal, isFalse);
      expect(logs.join(), contains('event=api.add_code.timed_out'));
      if (expired) {
        now += 600001;
        elapsed += 600001;
      }
      await controller.resumeOrReplace();
      expect(controller.view.phase, AddCodePhase.cancelled);
      expect(port.cancelRequests, 1);
    });
  }

  test('repeated rejection coalesces one remote cancellation', () async {
    await controller.start();
    port.heldCancel = Completer<Map<String, dynamic>>();
    final first = controller.reject(mismatch: false);
    final second = controller.reject(mismatch: false);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    final count = port.cancelRequests;
    port.heldCancel!.completeError(TimeoutException('fixture_cancel_unknown'));
    await Future.wait([first, second]);
    expect(count, 1);
  });

  for (final expired in [false, true]) {
    for (final restored in [false, true]) {
      testWidgets('owner outcome text (expiry=$expired, restore=$restored)', (
        tester,
      ) async {
        await mountOwner(tester);
        await tester.runAsync(() async {
          await port.endOffer(
            state: expired ? 'expired' : 'cancelled',
            reason: expired ? 'pair_expired' : 'user_cancelled',
          );
          await controller.check();
        });
        if (restored) {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() => owner.close());
          controllerFixture.container.dispose();
          AddCodeDeadline.invalidateAll();
          open();
          await mountOwner(tester);
        } else {
          await tester.pumpAndSettle();
        }
        expect(
          find.text(
            expired
                ? 'This code expired. Make a new one.'
                : 'Your other device cancelled. It was not added.',
          ),
          findsOneWidget,
        );
        expect(
          tester.widget<AddCodeScreen>(find.byType(AddCodeScreen)).screen,
          expired ? AddCodeFrame.aExpired : AddCodeFrame.aPeerCancelled,
        );
      });
    }
  }

  for (final unverified in [false, true]) {
    testWidgets('owner unknown evidence keeps its frame ($unverified)', (
      tester,
    ) async {
      await mountOwner(tester);
      await tester.runAsync(() async {
        await port.endOffer(state: 'expired', reason: 'pair_expired');
        if (unverified) {
          port.terminals.values.single['signature'] = '00' * 64;
        } else {
          port.omitTerminal = true;
          now += 600001;
          elapsed += 600001;
        }
        await controller.check();
      });
      await tester.pump();
      expect(
        tester.widget<AddCodeScreen>(find.byType(AddCodeScreen)).screen,
        AddCodeFrame.aUnknown,
      );
      expect(find.text('Checking the result…'), findsOneWidget);
      expect(find.text('This code expired. Make a new one.'), findsNothing);
      expect(
        find.text('Your other device cancelled. It was not added.'),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final boundary in [
    'immediate',
    'refresh',
    'delivery',
    'post_cancel_refresh',
    'post_cancel_delivery',
    'late_terminal',
    'late_timeout',
    'restart',
  ]) {
    test('cancel then new code creates a fresh offer: $boundary', () async {
      if (boundary.contains('delivery')) {
        await owner.close();
        controllerFixture.container.dispose();
        open(automatic: true);
      }
      await controller.start();
      expect(controller.view.phase, AddCodePhase.showingCode);
      final cancelledCode = controller.view.code;
      final first = (await store.readSnapshot())['addCodeOwner'];
      final oldPair =
          first['offer']['body']['invitation']['body']['qr']['pair_id'];
      // A refresh already on the wire can return its pre-cancel snapshot after
      // the foreground cancel and even after the next offer is published.
      Future<void>? refreshing;
      if ([
        'refresh',
        'delivery',
        'late_terminal',
        'late_timeout',
      ].contains(boundary)) {
        port.holdNextStatus();
        if (boundary == 'delivery') {
          AddCodeDelivery.delivered(store.binding, oldPair, 'old-offer-hint');
        } else {
          refreshing = owner.check();
        }
        await port.statusStarted!.future;
      }
      await controller.reject(mismatch: false);
      expect(controller.view.phase, AddCodePhase.cancelled);
      expect(controller.view.code, isEmpty);
      expect(controller.view.outcome, AddCodeOutcome.refused);
      if (boundary == 'post_cancel_refresh') await controller.check();
      if (boundary == 'post_cancel_delivery') {
        final reads = port.statusReads;
        AddCodeDelivery.delivered(
          store.binding,
          oldPair,
          'cancelled-offer-hint',
        );
        await Future<void>.delayed(Duration.zero);
        expect(port.statusReads, reads);
      }
      if (boundary == 'restart') {
        await owner.close();
        controllerFixture.container.dispose();
        AddCodeDeadline.invalidateAll();
        open();
        await controller.start();
      }
      await controller.newCode();
      expect(port.offers.length, 2);
      expect(controller.view.phase, AddCodePhase.showingCode);
      expect(controller.view.code == cancelledCode, isFalse);
      if (port.heldStatus != null) {
        port.releaseStatus(
          terminal: boundary == 'late_terminal',
          timeout: boundary == 'late_timeout',
        );
        if (refreshing != null) await refreshing;
        await Future<void>.delayed(Duration.zero);
        expect(
          logs.join(),
          contains(
            boundary == 'late_timeout'
                ? 'errorCode=e2e_pair_unknown'
                : 'state=status_superseded',
          ),
        );
      }
      await controller.check();
      final next = (await store.readSnapshot())['addCodeOwner'];
      expect(next['state'], 'offered');
      expect(next['rejection'], isNull);
      expect(
        next['request']['request']['clientActionId'] ==
            first['request']['request']['clientActionId'],
        isFalse,
      );
      expect(
        next['offer']['body']['invitation']['body']['qr']['pair_id'] == oldPair,
        isFalse,
      );
      expect(controller.view.phase, AddCodePhase.showingCode);
      expect(controller.view.code == cancelledCode, isFalse);
      expect(logs.join(), contains('state=cancelled'));
      expect(logs.join(), isNot(contains(cancelledCode)));
    });
  }

  test('cancel settles even when the status budget is exhausted', () async {
    await controller.start();
    for (var i = 0; i < 35; i++) {
      await controller.check();
    }
    final cancelledCode = controller.view.code;
    final reads = port.statusReads;
    await controller.reject(mismatch: false);
    expect(controller.view.phase, AddCodePhase.cancelled);
    expect(port.statusReads, reads);
    await controller.newCode();
    expect(port.offers.length, 2);
    expect(controller.view.phase, AddCodePhase.showingCode);
    expect(controller.view.code == cancelledCode, isFalse);
    expect(logs.join(), contains('state=status_budget_exhausted'));
  });

  test(
    'restart reconciles a lost cancel reply before creating a new offer',
    () async {
      await controller.start();
      final cancelledCode = controller.view.code;
      port.loseCancel = true;
      await controller.reject(mismatch: false);
      expect(controller.view.phase, AddCodePhase.unknown);
      await controller.newCode();
      expect(port.offers.length, 1);
      expect(logs.join(), contains('errorCode=e2e_pair_unknown'));
      expect(logs.join(), contains('errorRuntimeType=TimeoutException'));
      await owner.close();
      controllerFixture.container.dispose();
      AddCodeDeadline.invalidateAll();
      open();
      await controller.start();
      expect(controller.view.phase, AddCodePhase.cancelled);
      await controller.newCode();
      expect(port.offers.length, 2);
      expect(controller.view.phase, AddCodePhase.showingCode);
      expect(controller.view.code == cancelledCode, isFalse);
    },
  );

  for (final lostReply in [false, true]) {
    test(
      'automatic expiry recovers cancellation failure lostReply=$lostReply',
      () async {
        await controller.start();
        final action = (await store
            .readSnapshot())['addCodeOwner']['request']['request']['clientActionId'];
        port.failCancel = !lostReply;
        port.loseCancel = lostReply;
        now += 600001;
        elapsed += 600001;
        await controller.check();
        expect(controller.view.phase, AddCodePhase.unknown);
        expect(controller.view.isTerminal, isFalse);
        expect(logs.join(), contains('event=api.add_code.timed_out'));
        expect(logs.join(), contains('errorRuntimeType=TimeoutException'));
        expect(port.cancelRequests, 1);
        await controller.check();
        expect(controller.view.phase, AddCodePhase.cancelled);
        expect(controller.view.code, isEmpty);
        expect(port.cancelActions, everyElement(action));
        expect(logs.join(), contains('state=cancelled'));
        await controller.newCode();
        expect(port.offers, hasLength(2));
      },
    );
  }

  test(
    'expiry cancellation retries with exhausted observation quota',
    () async {
      await controller.start();
      port.failCancel = true;
      now += 600001;
      elapsed += 600001;
      await controller.check();
      expect(controller.view.phase, AddCodePhase.unknown);
      await store.transaction((s) async {
        s['addCodeOwner']['statusReads'] = 30;
        s['addCodeOwner'].remove('statusReadBudget');
      });
      await controller.check();
      expect(controller.view.phase, AddCodePhase.cancelled);
      expect(port.cancelRequests, 2);
      expect(port.cancelActions.toSet(), hasLength(1));
      expect(logs.join(), contains('state=status_budget_exhausted'));
    },
  );

  test('invalid cancel evidence cannot retire an unresolved offer', () async {
    await controller.start();
    port.corruptTerminal = true;
    await controller.reject(mismatch: false);
    expect(controller.view.phase, AddCodePhase.unknown);
    await controller.newCode();
    expect(port.offers.length, 1);
    expect((await store.readSnapshot())['addCodeOwner']['state'], 'offered');
    expect(logs.join(), contains('reason=invalid_signature'));
    expect(logs.join(), contains('errorRuntimeType=FormatException'));
    expect(logs.join(), contains('errorCode=e2e_code_unavailable'));
  });
}

/// Signed, correlated connector responses without a relay, subprocess or socket.
final class _OwnerPort implements AddCodeOwnerPort {
  _OwnerPort(this.vectors);
  final Map<String, dynamic> vectors;
  final offers = <Map<String, dynamic>>[];
  final terminals = <String, Map<String, dynamic>>{};
  int statusReads = 0, cancelRequests = 0;
  final cancelStarted = Completer<void>();
  Completer<Map<String, dynamic>>? heldCancel;
  bool loseCancel = false, corruptTerminal = false, omitTerminal = false;
  bool failCancel = false;
  final cancelActions = <String>[];
  Completer<void>? statusStarted;
  Completer<Map<String, dynamic>>? heldStatus;
  Map<String, dynamic>? _heldReply;

  Map<String, dynamic> copy(dynamic value) =>
      protocolMap(parseCanonical(canonical(value)));

  Future<Map<String, dynamic>> signed(
    String kind,
    Map<String, dynamic> body,
  ) async {
    final pair = await Ed25519().newKeyPairFromSeed(
      unhex(vectors['seeds']['connector']),
    );
    try {
      final payload = kind == 'invitation'
          ? [
              ...utf8.encode('UnboundChat/trusted_add_v1/invitation\x00'),
              ...canonical(body),
            ]
          : TrustedAddCode.signaturePayload(kind, body);
      return {
        'body': body,
        'signature': hex((await Ed25519().sign(payload, keyPair: pair)).bytes),
      };
    } finally {
      pair.destroy();
    }
  }

  Future<void> endOffer({required String state, required String reason}) async {
    final offer = offers.last;
    final invitation = offer['body']['invitation'];
    final pairId = invitation['body']['qr']['pair_id'] as String;
    terminals[pairId] = await signed('terminal-receipt', {
      'extension': 'trusted_add_code_v1',
      'revision': 6,
      'binding': invitation['body']['qr']['binding'],
      'pair_id': pairId,
      'offer_hash': await TrustedAddCode.hash(offer),
      'invitation_hash': await TrustedAddCode.hash(invitation),
      'transcript_hash': null,
      'predecessor_epoch': invitation['body']['epoch'],
      'predecessor_hash': invitation['body']['list_hash'],
      'plans': <dynamic>[],
      'state': state,
      'reason': reason,
    });
  }

  void holdNextStatus() {
    statusStarted = Completer<void>();
    heldStatus = Completer<Map<String, dynamic>>();
  }

  void releaseStatus({bool terminal = false, bool timeout = false}) {
    if (timeout) {
      heldStatus!.completeError(TimeoutException('old_status_reply_lost'));
    } else {
      heldStatus!.complete({
        ..._heldReply!,
        if (terminal) 'terminal': terminals[_heldReply!['pair_id']],
      });
    }
  }

  @override
  Future<E2eAddAuthority> authority() async => E2eAddAuthority.allowed;

  @override
  Future<Map<String, dynamic>> offer(Map<String, dynamic> request) async {
    final body = protocolMap(request['request']);
    final ticket = copy(vectors['ticket']);
    for (final key in ['origin', 'locator', 'record_id', 'record_salt']) {
      ticket[key] = body[key];
    }
    final invitation = copy(vectors['offer']['body']['invitation']['body']);
    invitation['qr']['url'] = 'wss://mailbox.example/e2e/v1';
    invitation['qr']['pair_id'] = hex(randomBytes(16));
    final offerBody = copy(vectors['offer']['body']);
    for (final key in [
      'origin',
      'locator',
      'record_id',
      'record_salt',
      'requester',
    ]) {
      offerBody[key] = body[key];
    }
    offerBody['offer_action_id'] = body['clientActionId'];
    offerBody['ticket_hash'] = await TrustedAddCode.hash(ticket);
    offerBody['invitation'] = await signed('invitation', invitation);
    final offer = await signed('offer', offerBody);
    offers.add(offer);
    return {'offer': offer, 'ticket': ticket};
  }

  @override
  Future<Map<String, dynamic>> frame(Map<String, dynamic> frame) async => {
    'type': frame['type'] == 'add_code_put'
        ? 'add_code_stored'
        : 'add_code_deleted',
    'locator': frame['locator'] ?? frame['record']['header']['locator'],
    'record_hash':
        frame['record_hash'] ?? await TrustedAddCode.hash(frame['record']),
  };

  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) async {
    final offer = offers.singleWhere(
      (o) =>
          o['body']['invitation']['body']['qr']['pair_id'] == body['pair_id'],
    );
    final invitation = offer['body']['invitation'];
    if (operation == 'trusted_add_cancel') {
      cancelRequests++;
      if (!cancelStarted.isCompleted) cancelStarted.complete();
      cancelActions.add(body['clientActionId'] as String);
      if (failCancel) {
        failCancel = false;
        throw TimeoutException('cancel_offline');
      }
      if (heldCancel != null) return heldCancel!.future;
      terminals[body['pair_id']] ??= await signed('terminal-receipt', {
        'extension': 'trusted_add_code_v1',
        'revision': 6,
        'binding': invitation['body']['qr']['binding'],
        'pair_id': body['pair_id'],
        'offer_hash': await TrustedAddCode.hash(offer),
        'invitation_hash': await TrustedAddCode.hash(invitation),
        'transcript_hash': null,
        'predecessor_epoch': invitation['body']['epoch'],
        'predecessor_hash': invitation['body']['list_hash'],
        'plans': <dynamic>[],
        'state': 'cancelled',
        'reason': body['reason'],
      });
      if (corruptTerminal) terminals[body['pair_id']]!['signature'] = '00' * 64;
      if (loseCancel) {
        loseCancel = false;
        throw TimeoutException('lost_cancel_reply');
      }
    } else {
      expect(operation, 'trusted_add_status');
      statusReads++;
    }
    final reply = <String, dynamic>{
      'pair_id': body['pair_id'],
      'offer_hash': await TrustedAddCode.hash(offer),
      if (!omitTerminal && terminals[body['pair_id']] != null)
        'terminal': terminals[body['pair_id']],
    };
    if (operation == 'trusted_add_status' &&
        statusStarted != null &&
        !statusStarted!.isCompleted) {
      _heldReply = copy(reply);
      statusStarted!.complete();
      return heldStatus!.future;
    }
    return reply;
  }

  @override
  Future<E2eDeviceChange> continueMembership(
    String pairId,
    Map<String, dynamic> device,
    Future<void> Function() authorize,
  ) async => throw StateError('An unredeemed offer cannot change membership');
}

final class _Navigation extends NavigatorObserver {
  int pops = 0;
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pops++;
    super.didPop(route, previousRoute);
  }
}

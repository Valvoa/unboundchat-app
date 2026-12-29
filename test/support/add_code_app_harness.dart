// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/services/e2e/add_code_joiner.dart';
import 'package:unboundchat/services/e2e/add_code_owner.dart';
import 'package:unboundchat/services/e2e/add_code_relay.dart';
import 'package:unboundchat/services/e2e/add_code_refresh.dart';
import 'package:unboundchat/services/e2e/add_code_wire.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_device_port.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_devices.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_add_code_wire.dart';

class AddCodeAppHarness implements AddCodeOwnerPort, HermesE2eDevicePort {
  AddCodeAppHarness({
    this.namespace = '',
    this.automatic = false,
    this.mailboxUrl = 'wss://mail.test/e2e/v1',
    this.connectorUrl = 'wss://mail.test/e2e/v1',
    this.relayOrigin = 'https://mail.test',
    this.epochs = 1,
  });
  final String mailboxUrl, connectorUrl, relayOrigin;
  final String namespace;
  final bool automatic;

  /// Length of the agent's signed membership history before the add.
  final int epochs;

  /// Refuses one Pair send with this connector code after [pairErrorSkip]
  /// successful sends, independently of the membership history.
  String? pairError;
  int pairErrorSkip = 0;

  String? _takePairError() {
    if (pairError == null) return null;
    if (pairErrorSkip > 0) {
      pairErrorSkip--;
      return null;
    }
    final code = pairError;
    pairError = null;
    return code;
  }

  late Process process;
  final _pending = <int, Completer<Map<String, dynamic>>>{};
  int _sequence = 0, now = 0, installed = 0;
  late String binding;
  late AddCodeOwner a;
  late AddCodeJoiner b;
  late SecureProtocolStore ownerStore, local;
  late BindingKeys ownerKeys;
  late HermesE2eDevices devices;
  bool loseCommit = false, loseStatus = false, holdCommit = false;
  bool loseTicket = false, loseJoinStatus = false;
  bool holdTicketResult = false, failAbortReconnect = false;
  int failConnections = 0;
  int ticketReads = 0;
  final ticketPackets = <String>[];
  final pairFrames = <String>[];
  final dropPairOperations = <String>{};
  bool traceBootstrapFrames = false;
  final bootstrapFrames = <String, List<String>>{};
  bool loseOffer = false, losePublication = false;
  bool losePairResponse = false, loseEvidence = false;
  bool refreshDuringRevoke = false;
  int capacityFailures = 0, publishCalls = 0, deleteFailures = 0;
  int failLocalWrites = 0;
  int failRejectionWrites = 0;
  int failReplacementWrites = 0;
  final _mailboxes = <_Mailbox>[];

  Future<Map<String, dynamic>> call(
    String operation, [
    Map<String, dynamic> body = const {},
  ]) async {
    final id = ++_sequence, result = Completer<Map<String, dynamic>>();
    _pending[id] = result;
    process.stdin.writeln(
      jsonEncode({'id': id, 'operation': operation, 'body': body}),
    );
    return result.future.timeout(const Duration(seconds: 10));
  }

  Future<void> init({bool resetStorage = true}) async {
    if (resetStorage) FlutterSecureStorage.setMockInitialValues({});
    process = await Process.start('bun', [
      'run',
      'test/support/add_code_bridge.ts',
    ]);
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          final message = protocolMap(jsonDecode(line));
          for (final notice in message['notices'] as List? ?? []) {
            AddCodeDelivery.delivered(
              notice['envelope']['header']['binding'],
              notice['pair_id'],
              notice['envelope']['header']['id'],
            );
          }
          final result = _pending.remove(message['id']);
          if (message['error'] != null) {
            result?.completeError(FormatException(message['error']));
          } else {
            result?.complete(protocolMap(message['result']));
          }
        });
    // Test process diagnostics are content-free; retain them without printing
    // request/response bodies or private fixture material on a failed test.
    unawaited(process.stderr.drain<void>());
    final initial = await call('init', {
      'origin': relayOrigin,
      'connectorUrl': connectorUrl,
      'epochs': epochs,
    });
    now = initial['now'];
    binding = initial['binding'];
    ownerStore = store('a', binding);
    ownerKeys = keys('a', binding);
    await ownerKeys.store.transaction(
      (s) async => s.addAll(protocolMap(initial['authority'])),
    );
    await ownerStore.transaction((s) async {
      for (final list in initial['chain'] as List) {
        await pinDeviceList(
          s,
          protocolMap(list),
          initial['list']['body']['owner_key'],
        );
      }
      s['mailbox'] = {'url': mailboxUrl, 'routing': 'hosted'};
    });
    devices = HermesE2eDevices(
      store: ownerStore,
      keys: ownerKeys,
      gateway: () async => this,
      commitAndReconnect: (body) async {
        if (holdCommit) return;
        final result = await call('commit', body);
        if (refreshDuringRevoke &&
            body['list']['body']['devices'].length == 1) {
          refreshDuringRevoke = false;
          // QA204: the signed chain and a new-epoch scope arrive before the
          // commit result. Concurrent readers must not retain the revoke fence.
          final client = await ownerClient();
          await client.installList(
            protocolMap(result['list']),
            initial['list']['body']['owner_key'],
          );
          final snapshot = await call('snapshot');
          await Future.wait([
            for (final wire in snapshot['envelopes'])
              client.receive(canonical(wire)),
            devices.authority(),
          ]);
          throw TimeoutException('lost_revoke_response');
        }
        if (loseCommit) {
          loseCommit = false;
          throw TimeoutException('lost_response');
        }
        await ownerStore.transaction((s) async {
          await pinDeviceList(s, protocolMap(result['list']), s['owner']);
          s['membershipConfirmed'] = s['listHash'];
          s.remove('deviceChange');
        });
        await ownerKeys.activate(
          protocolMap(result['list']),
          initial['list']['body']['owner_key'],
        );
      },
    );
    a = owner();
    local = store('b', 'gw-add-code-local');
    b = joiner();
  }

  AddCodeOwner owner() => AddCodeOwner(
    store: ownerStore,
    keys: ownerKeys,
    journal: store('a', binding, ProtocolRecord.addCodeRejection),
    port: this,
    origin: relayOrigin,
    now: () => now,
    automatic: automatic,
  );

  Future<ProtocolClient> ownerClient() async => ProtocolClient(
    store: ownerStore,
    keys: ownerKeys,
    endpoint: (await ownerKeys.publicDevice())['id'],
    recipientKey: await ownerKeys.recipient(),
    sign: ownerKeys.sign,
    validatePayload: (_, _) {},
  );

  SecureProtocolStore store(
    String partition,
    String id, [
    ProtocolRecord record = ProtocolRecord.state,
  ]) => SecureProtocolStore(
    identity: identity(partition),
    binding: id,
    record: record,
    storage: _FaultStorage(this),
    requireCurrent: () {},
  );
  BindingKeys keys(String partition, String id) =>
      BindingKeys(store(partition, id, ProtocolRecord.authority));

  LocalDataIdentity identity(String partition) =>
      LocalDataIdentity.authenticated('$namespace$partition');

  AddCodeRelay relay() => AddCodeRelay(
    origin: Uri.parse(relayOrigin),
    dio: Dio()..httpClientAdapter = _Http(this),
  );

  AddCodeJoiner joiner() => AddCodeJoiner(
    local: local,
    storeFor: (id) => store('b', id),
    keysFor: (id) => keys('b', id),
    journalFor: (id) => store('b', id, ProtocolRecord.addCodeRejection),
    relay: relay(),
    removeRevokedBinding: (id) => HermesE2eGatewayStore(
      identity: identity('b'),
      requireCurrent: () {},
    ).removeBinding(id),
    connect: (_, _) async {
      if (failConnections > 0) {
        failConnections--;
        throw TimeoutException('fixture_connect_unknown');
      }
      final mailbox = _Mailbox(this);
      _mailboxes.add(mailbox);
      return mailbox;
    },
    install: (state, provisional, url) async {
      await state.requireAddCodeAdmission(await state.readSnapshot());
      final source = await provisional.store.readSnapshot();
      await keys(
        'b',
        state.binding,
      ).store.transaction((s) async => s.addAll(source));
      await HermesE2eGatewayStore(
        identity: identity('b'),
        requireCurrent: () {},
      ).paired(state, url: url, routing: 'hosted');
      installed++;
    },
    now: () => now,
    automatic: automatic,
  );

  Future<void> releaseTicketResults() async {
    holdTicketResult = false;
    await call('release_ticket_results');
  }

  Future<void> comparing() async {
    await a.start();
    await b.submit(a.view.code);
    await b.presented();
    await settle();
    await a.check();
  }

  Future<void> settle() async {
    for (final mailbox in _mailboxes) {
      await mailbox._tail;
    }
  }

  Future<void> confirmB() async {
    await b.match();
    await settle();
    await a.check();
  }

  Future<void> advance(int ms) async {
    now = (await call('advance', {'ms': ms}))['now'];
  }

  Future<Map<String, dynamic>> joining() async =>
      protocolMap((await local.readSnapshot())['joining']);

  Future<void> chat(String partition) async {
    final state = store(partition, binding),
        authority = keys(partition, binding);
    final client = ProtocolClient(
      store: state,
      keys: authority,
      endpoint: (await authority.publicDevice())['id'],
      recipientKey: await authority.recipient(),
      sign: authority.sign,
      validatePayload: (_, _) {},
    );
    final scope = await call('chat_scope', {
      'endpoint': (await authority.publicDevice())['id'],
    });
    final outgoing = await client.queue({
      'kind': 'app_v3',
      'operation': 'actions',
      'request_id': hex(randomBytes(16)),
      'scope': scope['scope'],
      'body': scope['action'],
      'preview': null,
    }, now: now);
    final result = await call('chat', {'envelope': parseCanonical(outgoing)});
    Map<String, dynamic>? reply;
    for (final envelope in result['envelopes']) {
      final payload = await client.receive(canonical(envelope));
      if (payload?['operation'] == 'event') reply = payload;
      if (payload?['operation'] == 'error') {
        throw StateError('chat_dispatch_rejected');
      }
    }
    if (reply?['body']?['content'] != 'fixture reply') {
      throw StateError('chat_roundtrip_failed');
    }
  }

  /// Model a counterfeit root with an otherwise valid network comparison. The
  /// malicious peer is deliberately given B's signature, but no local tap.
  Future<void> counterfeitComparison() async {
    final pending = await joining(),
        key = keys('b', (await joining())['keyBinding']);
    final state = store('b', binding),
        op = (await state.readSnapshot())['addCode'];
    final body = <String, dynamic>{
      ...await TrustedAddCode.comparisonContext(
        protocolMap(pending['offer']),
        protocolMap(op['transcript']),
      ),
      'sas_commitment': pending['offer']['body']['sas_commitment'],
      'confirmation_action_id': hex(randomBytes(16)),
    };
    final comparison = {
      'body': body,
      'signature': hex(
        (await key.sign(
          TrustedAddCode.signaturePayload('joiner-comparison', body),
        )).bytes,
      ),
    };
    // Network proof storage must never manufacture localConsent.
    await state.transaction((s) async {
      s['addCode']['comparison'] = comparison;
    });
    final wire = AddCodeWire(
      store: state,
      keys: key,
      offer: protocolMap(pending['offer']),
      device: protocolMap(pending['device']),
    );
    await call('pair', await wire.seal('comparison', comparison, now));
    await a.check();
  }

  @override
  Future<E2eAddAuthority> authority() => devices.authority();
  @override
  Future<Map<String, dynamic>> offer(Map<String, dynamic> body) async {
    final packet = await call('offer', body);
    final result = await openHermesAddCode(
      packet,
      ProtocolClient(
        store: ownerStore,
        keys: ownerKeys,
        endpoint: (await ownerKeys.publicDevice())['id'],
        recipientKey: await ownerKeys.recipient(),
        sign: ownerKeys.sign,
        validatePayload: (_, _) {},
      ),
    );
    if (loseOffer) {
      loseOffer = false;
      throw TimeoutException('lost_offer_response');
    }
    return protocolMap(result['body']);
  }

  @override
  Future<Map<String, dynamic>> frame(Map<String, dynamic> body) async {
    if (body['type'] == 'add_code_put') {
      publishCalls++;
      if (capacityFailures > 0) {
        capacityFailures--;
        throw const FormatException('locator_capacity');
      }
    }
    if (body['type'] == 'add_code_delete' && deleteFailures > 0) {
      deleteFailures--;
      throw TimeoutException('lost_cleanup_response');
    }
    final result = await call('frame', body);
    if (body['type'] == 'add_code_put' && losePublication) {
      losePublication = false;
      throw TimeoutException('lost_publication_response');
    }
    return result;
  }

  @override
  Future<Map<String, dynamic>> pairOffer(
    String actionId, {
    Map<String, dynamic>? codeRequest,
  }) => offer(codeRequest!);
  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) async {
    final result = await call('request', {
      'operation': operation,
      'body': body,
    });
    if (loseStatus && operation == 'trusted_add_status') {
      throw TimeoutException('lost_response');
    }
    return result;
  }

  @override
  Future<E2eDeviceChange> continueMembership(
    String pairId,
    Map<String, dynamic> device,
    Future<void> Function() authorize,
  ) async {
    return devices.addCode(pairId, device, authorize);
  }

  Future<void> close() async {
    await a.close();
    await b.close();
    await process.stdin.close();
    await process.exitCode.timeout(const Duration(seconds: 5));
  }
}

class _FaultStorage extends FlutterSecureStorage {
  _FaultStorage(this.harness);
  final AddCodeAppHarness harness;
  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value != null &&
        value.contains('addCodeReplacement') &&
        harness.failReplacementWrites > 0) {
      harness.failReplacementWrites--;
      throw StateError('injected_replacement_failure');
    }
    if (key.endsWith('.addCodeRejection') && harness.failRejectionWrites > 0) {
      harness.failRejectionWrites--;
      throw StateError('injected_binding_journal_failure');
    }
    if (key.endsWith('.gw-add-code-local.state') &&
        harness.failLocalWrites > 0) {
      harness.failLocalWrites--;
      throw StateError('injected_operation_journal_failure');
    }
    await super.write(
      key: key,
      value: value,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    );
  }
}

class _Http implements HttpClientAdapter {
  _Http(this.harness);
  final AddCodeAppHarness harness;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancelFuture,
  ) async {
    final ticket = options.uri.path.endsWith('/ticket');
    final packet = options.data as String;
    if (ticket) {
      harness.ticketReads++;
      harness.ticketPackets.add(packet);
    }
    final response = await harness.call('http', {
      'path': options.uri.path,
      'body': jsonDecode(options.data as String),
      'deferTicketResult': harness.holdTicketResult,
    });
    if (options.uri.path.endsWith('/status') && harness.loseJoinStatus) {
      harness.loseJoinStatus = false;
      if (harness.failAbortReconnect) harness.failConnections = 100;
      throw TimeoutException('lost_join_status_response');
    }
    if (options.uri.path.endsWith('/terminal') && harness.loseEvidence) {
      harness.loseEvidence = false;
      throw TimeoutException('lost_evidence_response');
    }
    if (options.uri.path.endsWith('/ticket') && harness.loseTicket) {
      harness.loseTicket = false;
      throw TimeoutException('lost_ticket_response');
    }
    return ResponseBody.fromString(
      jsonEncode(response['body']),
      response['status'],
    );
  }

  @override
  void close({bool force = false}) {}
}

class _Mailbox implements HermesMailboxSession {
  _Mailbox(this.harness);
  final AddCodeAppHarness harness;
  Future<void> _tail = Future.value();
  final _frames = StreamController<Map<String, dynamic>>();
  @override
  Future<void> publish(List<int> envelope) async =>
      throw UnsupportedError('Bootstrap has no App stream');
  late final _iterator = StreamIterator(_frames.stream);
  @override
  void send(Map<String, dynamic> frame) {
    harness.pairFrames.add(canonicalString(frame));
    final refusal = harness._takePairError();
    if (refusal != null) {
      _tail = _tail.then((_) => _frames.addError(FormatException(refusal)));
      return;
    }
    _tail = _tail
        .then((_) async {
          final result = await harness.call('pair', {
            ...frame,
            if (harness.traceBootstrapFrames)
              'dropOperations': harness.dropPairOperations.toList(),
          });
          if (result['operation'] != null) {
            harness.bootstrapFrames
                .putIfAbsent(result['operation'] as String, () => [])
                .add(canonicalString(frame));
          }
          if (harness.losePairResponse) {
            harness.losePairResponse = false;
            _frames.addError(TimeoutException('lost_pair_response'));
            return;
          }
          for (final row in result['frames']) {
            _frames.add(protocolMap(row));
          }
        })
        .catchError((Object error, StackTrace stack) {
          _frames.addError(error, stack);
        });
  }

  @override
  Future<Map<String, dynamic>> next() async {
    if (!await _iterator.moveNext().timeout(const Duration(seconds: 5))) {
      throw StateError('closed');
    }
    return _iterator.current;
  }

  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => null;
  @override
  Future<void> close() async {
    await _tail;
    await _iterator.cancel();
    unawaited(_frames.close());
  }
}

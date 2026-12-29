// SPDX-License-Identifier: MIT
// Process-isolated hosted actor. All protocol and presentation decisions remain
// in production providers; files are private, local supervisor controls.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/add_code_input.dart';
import 'package:unboundchat/features/e2e/data/e2e_devices_provider.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal_provider.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_relay.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';

import '../unit/services/e2e/cross_stack/add_matrix.dart';

void matrixWriteJson(String path, Object? value, {bool durable = true}) {
  File('$path.new')
    ..writeAsStringSync(jsonEncode(value), flush: durable)
    ..renameSync(path);
}

const r7OwnerBoundaries = [
  'creation',
  'publication',
  'stored',
  'ready',
  'approval',
  'plan',
  'commit',
];
const r7JoinerBoundaries = [
  'intent',
  'selected',
  'context',
  'chain',
  'proof',
  'commit',
  'install',
];

Set<String> matrixDurableBoundaries(Map<String, dynamic> s, bool owner) {
  final op = s['addAuto'];
  final survivors = s['r7Survivors'];
  // The runtime can persist plan-start before the foreground owner consumes it.
  final runtimePlan =
      owner &&
      op is Map &&
      op['group'] != null &&
      survivors is Map &&
      survivors.values.any(
        (row) =>
            row is Map && row['start']?['body']?['group_id'] == op['group'],
      );
  return {
    if (!owner && s['r7Joining'] != null) 'intent',
    if (!owner && s['r7Joining']?['terminal'] == true) 'install',
    if (op is Map) ...{
      if (owner && op['creation'] != null) 'creation',
      if (owner && op['put'] != null) 'publication',
      if (owner && op['stored'] != null) 'stored',
      if (owner && op['ready'] != null) 'ready',
      if (owner && op['approval'] != null) 'approval',
      if (owner && (op['start'] != null || runtimePlan)) 'plan',
      if (!owner && op['packet'] != null) 'selected',
      if (!owner && op['result'] != null) 'context',
      if (!owner && op['hello'] != null) 'chain',
      if (!owner && op['submission'] != null) 'proof',
      if (op['committedEvidence'] != null) 'commit',
    },
  };
}

/// Native method-channel replacement only: persist before interrupting ACK.
/// Arming never alters protected protocol bytes or supplies consent/evidence.
void installMatrixStorage(
  String root, {
  required String actorRoot,
  required bool owner,
  void Function(String, String)? onWrite,
}) {
  Directory(actorRoot).createSync(recursive: true);
  final seen = <String>{};
  final events = <Map<String, dynamic>>[];
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, (call) async {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        final key = args['key'] as String;
        final suffix = hex(await sha256(utf8.encode(key)));
        final file = File('$root/protected-$suffix.json');
        final values = file.existsSync()
            ? Map<String, String>.from(
                jsonDecode(file.readAsStringSync()) as Map,
              )
            : <String, String>{};
        if (call.method == 'read') return values[key];
        if (call.method != 'write') {
          throw StateError('unsupported_secure_storage_operation');
        }
        final value = args['value'] as String;
        values[key] = value;
        matrixWriteJson(file.path, values);
        onWrite?.call(key, value);
        // Secure storage also holds non-JSON plugin records.
        if (!value.startsWith('{')) return null;
        final state = protocolMap(jsonDecode(value));
        final boundaries = matrixDurableBoundaries(state, owner);
        final added = boundaries.difference(seen);
        for (final boundary in added) {
          events.add({'boundary': boundary});
        }
        seen.addAll(boundaries);
        if (added.isNotEmpty) {
          matrixWriteJson('$actorRoot/events.json', events);
        }
        final arm = File('$actorRoot/arm.json');
        if (arm.existsSync()) {
          final target = protocolMap(jsonDecode(arm.readAsStringSync()));
          if (boundaries.contains(target['boundary'])) {
            arm.deleteSync();
            matrixWriteJson('$actorRoot/reached.json', {
              'boundary': target['boundary'],
              'persistedBeforeAck': true,
            });
            final release = File('$actorRoot/release');
            while (!release.existsSync()) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            release.deleteSync();
          }
        }
        return null;
      });
}

Future<void> runMatrixActor({
  required Map<String, dynamic> inputs,
  required List<String> logs,
  LocalDataIdentity? identity,
  HermesE2eRuntime? runtime,
  DriftHermesMessengerRepository? repository,
  AppDatabase? db,
  HermesE2eGatewayStore? registry,
  String? binding,
}) async {
  final root = inputs['storageRoot'] as String? ?? inputs['root'] as String;
  final actorRoot = inputs['actorRoot'] as String;
  final owner = inputs['actorRole'] == 'owner';
  final recovered = runtime == null;
  binding ??= inputs['binding'] as String? ?? 'gw-matrix-unassigned';
  identity ??= LocalDataIdentity.authenticated(inputs['identity'] as String);
  db ??= AppDatabase.forTesting(
    NativeDatabase(File('$root/app.sqlite')),
    localDataIdentity: identity,
  );
  repository ??= DriftHermesMessengerRepository(db);
  registry ??= HermesE2eGatewayStore(identity: identity, requireCurrent: () {});
  runtime ??= HermesE2eRuntime(
    identity: identity,
    repository: repository,
    requireCurrent: () {},
  );
  final app = MatrixApp(
    side: owner ? 'owner' : 'joiner',
    identity: identity,
    runtime: runtime,
    registry: registry,
    repository: repository,
    db: db,
    relay: inputs['relay'] as String,
    timers: MatrixTimers(),
    binding: binding,
    databasePath: '$root/app.sqlite',
  );
  final clock = Stopwatch()..start();
  final transitions = <Map<String, dynamic>>[];
  String? last;
  void publish() {
    final v = app.controller.view;
    final signature = '${v.phase.name}:${v.automatic}:${v.sas.isNotEmpty}';
    if (signature != last) {
      last = signature;
      transitions.add({
        'phase': v.phase.name,
        'automatic': v.automatic,
        'hasSas': v.sas.isNotEmpty,
        'elapsedMs': clock.elapsedMilliseconds,
      });
    }
    // This is a transient observer snapshot, never crash-recovery authority.
    // Fsync at 40 Hz on both actors serializes the protocol behind the probe.
    // Protected records and boundary receipts above remain durable.
    matrixWriteJson('$actorRoot/state.json', {
      ...app.state(),
      'automatic': v.automatic,
      'hasSas': v.sas.isNotEmpty,
      'localRejectionDurable': v.localRejectionDurable,
      'transitions': transitions,
      'elapsedMs': clock.elapsedMilliseconds,
      'flag': trustedAddAutoEnabled,
    }, durable: false);
  }

  app.controller.setForeground(true);
  app.observeOutcome = publish;
  final timer = Timer.periodic(
    const Duration(milliseconds: 25),
    (_) => publish(),
  );
  var stopped = false;
  final pending = <Future<void>>[];
  try {
    if (recovered) await runtime.start(await registry.gateways());
    // Starting a fresh owner would issue a code before the supervisor can arm
    // the first durable boundary. Resume only when explicitly requested.
    if (!owner || inputs['resume'] == true) {
      unawaited(app.act(app.controller.start));
    }
    matrixWriteJson('$actorRoot/ready.json', {
      'binding': binding,
      'identity': owner ? 'hosted-fixture-0' : inputs['identity'],
      'flag': trustedAddAutoEnabled,
    });
    while (!stopped) {
      final commands =
          Directory(actorRoot)
              .listSync()
              .whereType<File>()
              .where((f) => f.path.endsWith('.command.json'))
              .toList()
            ..sort((a, b) => a.path.compareTo(b.path));
      for (final file in commands) {
        final request = protocolMap(jsonDecode(file.readAsStringSync()));
        file.deleteSync();
        Future<void> execute() async {
          final response = <String, dynamic>{'ok': true};
          try {
            switch (request['operation']) {
              case 'start':
                await app.act(app.controller.start);
              case 'new':
                await app.act(app.controller.newCode);
              case 'submit':
                var code = request['code'] as String;
                if (request['qr'] == true) {
                  final parsed = decodeAddCodePayload(
                    'ubc-add:1:  ${code.toLowerCase().replaceAll('-', ' - ')}  ',
                  );
                  if (parsed == null) throw StateError('scan_payload_rejected');
                  code = normalizeAddCodeInput(parsed);
                }
                await app.act(() => app.controller.submit(code));
                await app.act(app.controller.presented);
              case 'presented':
                await app.act(app.controller.presented);
              case 'match':
                await app.act(app.controller.match);
              case 'cancel':
                await app.act(() => app.controller.reject(mismatch: false));
              case 'enrolled_endpoint':
                response['endpoint'] = app.controller.view.deviceId;
              case 'code':
                response['code'] = app.controller.view.code;
              case 'sas':
                response['sas'] = app.controller.view.sas;
              case 'remove':
                final target = request['binding'] as String;
                await app.container
                    .read(e2eBindingRemovalProvider)
                    .removeBinding(target);
              case 'revoke':
                final devices = app.container.read(
                  e2eDevicesControllerProvider(binding!).notifier,
                );
                await devices.refresh();
                final target = devices.devices.singleWhere(
                  (row) => row.id == request['endpoint'],
                );
                await devices.revoke(target.id);
              case 'chat':
                final target = request['binding'] as String;
                await runtime!.start(await registry!.gateways());
                final marker =
                    'cross-stack-private-matrix-${inputs['cases'][0]}'
                    '-${inputs['actorRole']}-${request['id']}';
                final end = Stopwatch()..start();
                while (!repository!.hasUsableConversationRoot(target)) {
                  if (end.elapsed.inSeconds > 60) {
                    throw TimeoutException('chat_scope_missing');
                  }
                  await Future<void>.delayed(const Duration(milliseconds: 100));
                }
                final result = await repository.createConversationWithText(
                  target,
                  marker,
                );
                if (result.value == null) {
                  throw StateError('chat_create_failed');
                }
                while (true) {
                  final rows = await db!.select(db.messages).get();
                  final replies = rows
                      .where(
                        (row) =>
                            row.conversationId ==
                                result.value!.localConversationId &&
                            row.content == 'echo:$marker',
                      )
                      .length;
                  if (replies > 1) throw StateError('duplicate_chat_reply');
                  if (replies == 1) break;
                  if (end.elapsed.inSeconds > 60) {
                    throw TimeoutException('chat_reply_missing');
                  }
                  await Future<void>.delayed(const Duration(milliseconds: 100));
                }
                response['chatReplies'] = 1;
              case 'snapshot':
                final local = await app.snapshot();
                var state = local;
                final joining = local['r7Joining'];
                if (joining is Map) {
                  state =
                      (await SecureProtocolStore(
                        identity: identity!,
                        binding: joining['keyBinding'] as String,
                        requireCurrent: () {},
                      ).readRecord()).snapshot ??
                      {};
                }
                final op = state['addAuto'] as Map? ?? {};
                response['journal'] = {
                  'state': op['state'],
                  'fenced': op['fence'] != null,
                  'creationDisabled': op['creationDisabled'] == true,
                  'statusReads': op['statusReads'] ?? 0,
                  'ticketReads': op['ticketReads'] ?? 0,
                  'selectedRevision': op['selectedRevision'],
                  'terminal': local['r7Joining']?['terminal'] == true,
                  'boundaries': matrixDurableBoundaries(state, owner).toList(),
                  'remainingMs': app.controller.view.remaining.inMilliseconds,
                  'expires': op['expires'],
                };
              case 'diagnostics':
                response['codes'] = logs
                    .expand(
                      (line) => RegExp(
                        r'(?:errorCode|reason|relayError)=([a-z][a-z0-9_]{0,63})(?:\s|$)',
                      ).allMatches(line).map((m) => m[1]!),
                    )
                    .toSet()
                    .toList();
                response['contentLeak'] = logs.any(
                  (line) => line.contains('cross-stack-private-matrix-'),
                );
              case 'stop':
                stopped = true;
              default:
                throw StateError('unknown_actor_command');
            }
          } on Object catch (error, stack) {
            // Only types and source locations cross the private command channel.
            response.addAll({
              'ok': false,
              'errorType': error.runtimeType.toString(),
              'locations': RegExp(r'([a-zA-Z0-9_]+\.dart):([0-9]+)')
                  .allMatches(stack.toString())
                  .take(6)
                  .map((m) => '${m[1]}:${m[2]}')
                  .toList(),
            });
          }
          publish();
          matrixWriteJson(
            '$actorRoot/${request['id']}.response.json',
            response,
          );
        }

        pending.add(execute());
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await Future.wait(pending).timeout(const Duration(seconds: 10));
  } finally {
    timer.cancel();
    final codes = logs
        .expand(
          (line) => RegExp(
            r'(?:errorCode|reason|relayError)=([a-z][a-z0-9_]{0,63})(?:\s|$)',
          ).allMatches(line).map((m) => m[1]!),
        )
        .toSet()
        .toList();
    matrixWriteJson('$actorRoot/diagnostics.json', {
      'codes': codes,
      'contentLeak': logs.any(
        (line) => line.contains('cross-stack-private-matrix-'),
      ),
    });
    await app.retire();
    if (recovered) {
      await runtime.close();
      await db.close();
    }
  }
}

// SPDX-License-Identifier: MIT
import 'add_code_session.dart';
import 'protocol/protocol.dart';
import 'protocol/trusted_add_auto.dart';
import 'trusted_add_auto_session.dart';
import 'trusted_add_auto_diagnostics.dart';
import 'trusted_add_auto_relay.dart';
import 'trusted_add_auto_wire.dart';
import 'trusted_add_auto_evidence_reader.dart';

/// Save the authenticated immutable start independently of ordinary App order.
Future<void> saveAddAutoPlanStart(
  SecureProtocolStore store,
  Map<String, dynamic> start,
) => traceAddAuto(
  AddAutoOperation.plan,
  AddAutoSide.survivor,
  () => store.transaction((s) => _savePlanStart(store, s, start)),
);

// Shared by the separate notice and embedded start. The caller owns the state
// transaction so a mismatched plan cannot leave a partially accepted r7 row.
Future<void> _savePlanStart(
  SecureProtocolStore store,
  Map<String, dynamic> s,
  Map<String, dynamic> start,
) async {
  final id = start['body']['plan_id'];
  final rows = protocolMap(s['r7Survivors'] ?? <String, dynamic>{});
  final old = rows[id];
  final predecessor = protocolMap(old?['predecessor'] ?? s['list']);
  await TrustedAddAuto.verifyMessage(
    'plan-start',
    start,
    predecessor['body']['connector']['sign_key'],
  );
  TrustedAddAutoSession.match(protocolMap(start['body']), {
    'binding': store.binding,
    'predecessor_epoch': predecessor['body']['epoch'],
    'predecessor_hash': await TrustedAddAuto.hash(predecessor),
    'next_epoch': (predecessor['body']['epoch'] as int) + 1,
  });
  if (old != null && canonicalString(old['start']) != canonicalString(start)) {
    protocolFail('idempotency_conflict');
  }
  if (rows.length >= 4096 && old == null) protocolFail('limit_exceeded');
  rows[id] ??= {
    'start': start,
    'predecessor': predecessor,
    'state': 'announced',
    'statusReads': 0,
  };
  s['r7Survivors'] = rows;
}

/// Never stage an r7 plan without verifying its embedded signed plan-start.
/// Ordinary r6 bindings retain their existing verifier and exact bytes.
Future<bool> saveAddAutoSurvivorPlan(
  SecureProtocolStore store,
  Map<String, dynamic> plan, {
  bool enabled = trustedAddAutoEnabled,
}) => traceAddAuto(
  AddAutoOperation.plan,
  AddAutoSide.survivor,
  () => store.transaction((s) async {
    if (plan.containsKey('add_auto_start')) {
      if (!enabled) protocolFail('upgrade_required');
      if (plan.containsKey('plan_binding')) protocolFail('invalid_shape');
      final start = protocolMap(plan['add_auto_start']);
      await _savePlanStart(store, s, start);
      TrustedAddAutoSession.match(plan, {'plan_id': start['body']['plan_id']});
    }
    if (plan['plan_binding'] != null) return true;
    final row = s['r7Survivors']?[plan['plan_id']];
    if (row == null) return true;
    if (!enabled) protocolFail('upgrade_required');
    if (['cleanup', 'terminal', 'committed'].contains(row['state'])) {
      return false;
    }
    final p = protocolMap(row['start']['body']);
    TrustedAddAutoSession.match(plan, {
      'plan_id': p['plan_id'],
      'previous': p['predecessor_hash'],
      'next_epoch': p['next_epoch'],
      'added': p['device'],
      'remove': <Object?>[],
    });
    final local = s['addAuto'];
    if (local?['group'] == p['group_id'] &&
        (local['fence'] != null ||
            local['creationDisabled'] == true ||
            local['intent'] != local['generation'] ||
            store.isAddAutoCreationDisabled(p['group_id'] as String) ||
            store.isAddAutoRejected(p['group_id'] as String))) {
      protocolFail('intent_invalidated');
    }
    row['plan'] ??= plan;
    row['state'] = 'staging';
    s['r7WaitingPlans']?.remove(plan['plan_id']);
    return true;
  }),
);

/// Recheck the protected row inside staging's transaction, after any queue wait.
/// A transport continuation cannot recreate a terminal or withdrawn r7 stage.
bool requireAddAutoStaging(
  SecureProtocolStore store,
  Map<String, dynamic> state,
  String planId, {
  bool enabled = trustedAddAutoEnabled,
}) {
  final row = state['r7Survivors']?[planId];
  if (row == null) {
    final legacy = state['addCodeSurvivors']?[planId];
    if (legacy != null) {
      requireGroupedAddCodeCreation(
        store,
        state,
        pairId: legacy['binding']['body']['pair_id'] as String,
      );
    }
    return true;
  }
  if (['cleanup', 'terminal', 'committed'].contains(row['state'])) return false;
  final group = row['start']['body']['group_id'] as String;
  final local = state['addAuto'];
  if (!enabled ||
      state['r7Negotiated']?['list_hash'] != state['listHash'] ||
      store.isAddAutoCreationDisabled(group) ||
      store.isAddAutoRejected(group) ||
      local?['group'] == group &&
          (local['fence'] != null ||
              local['creationDisabled'] == true ||
              local['intent'] != local['generation'])) {
    protocolFail('upgrade_required');
  }
  return true;
}

/// Historical rights use retained predecessor/proposal keys after removal,
/// rotation, bearer erasure and creation rollback. They never grant App access.
final class TrustedAddAutoSurvivor {
  TrustedAddAutoSurvivor({
    required this.store,
    required this.keys,
    required this.fetch,
  });
  final SecureProtocolStore store;
  final BindingKeys keys;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>) fetch;

  Future<void>? _reconciling;
  Future<void> reconcile() =>
      _reconciling ??= _reconcile().whenComplete(() => _reconciling = null);

  Future<void> _reconcile() => traceAddAuto(
    AddAutoOperation.read,
    AddAutoSide.survivor,
    () async {
      final rows = (await store.readSnapshot())['r7Survivors'] as Map? ?? {};
      var handled = 0;
      for (final id in rows.keys.cast<String>()) {
        final row = protocolMap(rows[id]);
        if (['terminal', 'committed'].contains(row['state'])) continue;
        if (handled++ >= 2) break;
        if (row['state'] == 'cleanup') {
          await _cleanup(id);
          continue;
        }
        final start = protocolMap(row['start']), p = protocolMap(start['body']);
        final who = await keys.publicDevice();
        final authority = await keys.store.readSnapshot();
        final slot =
            row['request']?['body']?['recipient'] ??
            (authority['addCodeEvidenceKeys']?[id]?['proposal'] != null
                ? 'proposal'
                : 'predecessor');
        final localOwner = (await store.readSnapshot())['addAuto'];
        if (localOwner?['owner'] == true &&
            localOwner?['group'] == p['group_id']) {
          // Use the foreground owner's narrower predecessor read even when
          // runtime recovery arrives first. This also keeps its status quota
          // separate from the six/minute historical survivor channel.
          await TrustedAddAutoSession(
            store: store,
            owner: true,
            sign: keys.sign,
            now: () => DateTime.now().millisecondsSinceEpoch,
          ).evidenceRequest(
            (localOwner['intent'] ?? (localOwner['generation'] as int) - 1)
                as int,
          );
        }
        final request = await store.transaction((s) async {
          final saved = s['r7Survivors'][id];
          final local = s['addAuto'];
          final previous =
              local?['group'] == p['group_id'] &&
                  local?['evidenceRequest']?['body']?['device_id'] == who['id']
              ? local['evidenceRequest']
              : saved['request'];
          final request = await trustedAddAutoEvidenceReader.request(
            s,
            endpoint: who['id'] as String,
            group: p['group_id'] as String,
            previous: previous == null ? null : protocolMap(previous),
            create: () async {
              final body = {
                ...TrustedAddAuto.mode,
                'group_id': p['group_id'],
                'binding': store.binding,
                'pair_id': p['pair_id'],
                'transcript_hash': p['transcript_hash'],
                'device_id': who['id'],
                'request_id': hex(randomBytes(16)),
                'recipient': slot,
                'plan_id': id,
                'plan_start_hash': await TrustedAddAuto.hash(start),
                'predecessor_epoch': p['predecessor_epoch'],
                'predecessor_hash': p['predecessor_hash'],
              };
              final signed = {
                'body': body,
                'signature': hex(
                  (await keys.sign(
                    TrustedAddAuto.signaturePayload('evidence-request', body),
                  )).bytes,
                ),
              };
              return signed;
            },
          );
          saved['request'] = request;
          return request;
        });
        final requestBody = protocolMap(request['body']);
        final recipient =
            requestBody['plan_id'] == null &&
                requestBody['recipient'] == 'predecessor'
            ? await keys.addCodeEvidenceRecipient(p['group_id'], 'predecessor')
            : authority['addCodeEvidenceKeys']?[id]?[requestBody['recipient']] ==
                  null
            ? await keys.recipient()
            : await keys.addCodeEvidenceRecipient(id, requestBody['recipient']);
        final evidence = await trustedAddAutoEvidenceReader.read(
          store: store,
          request: request,
          side: 'survivor',
          idle: true,
          idleInterval: const Duration(seconds: 25),
          fetch: () async => openTrustedAddAutoEvidence(
            request,
            await fetch(request),
            recipient: recipient,
            connectorSign: row['predecessor']['body']['connector']['sign_key'],
          ),
        );
        if (evidence != null) await apply(id, evidence);
      }
    },
  );

  Future<void> apply(String id, Map<String, dynamic> evidence) =>
      traceAddAuto(AddAutoOperation.install, AddAutoSide.survivor, () async {
        await store.transaction((s) async {
          final row = protocolMap(s['r7Survivors'][id]);
          final predecessor = protocolMap(row['predecessor']);
          final key = predecessor['body']['connector']['sign_key'];
          await TrustedAddAuto.verifyMessage('evidence-result', evidence, key);
          final b = protocolMap(evidence['body']);
          TrustedAddAutoSession.match(b, {
            'group_id': row['start']['body']['group_id'],
            'request': row['request']['body'],
          });
          if (['terminal', 'committed'].contains(row['state'])) {
            if (canonicalString(row['evidence']) != canonicalString(evidence)) {
              protocolFail('idempotency_conflict');
            }
            return;
          }
          if (['pending', 'unavailable'].contains(b['state'])) {
            row.remove('request');
            return;
          }
          if (b['state'] == 'noncommitted') {
            await TrustedAddAuto.verifyTerminal(
              protocolMap(b['terminal']),
              protocolMap(row['start']),
              key,
            );
            if (b['start'] != null &&
                canonicalString(b['start']) != canonicalString(row['start'])) {
              protocolFail('scope_mismatch');
            }
            if (b['plan'] != null) {
              await TrustedAddAuto.verifyMessage(
                'plan-binding',
                protocolMap(b['plan']),
                key,
              );
              TrustedAddAutoSession.match(protocolMap(b['plan']['body']), {
                ...protocolMap(row['start']['body']),
                'plan_start_hash': await TrustedAddAuto.hash(row['start']),
              });
            }
            row['state'] = 'cleanup';
            row['evidence'] = evidence;
            return;
          }
          if (canonicalString(b['start']) != canonicalString(row['start'])) {
            protocolFail('scope_mismatch');
          }
          await TrustedAddAuto.verifyCommit(
            protocolMap(b['receipt']),
            protocolMap(b['plan']),
            protocolMap(b['start']),
            protocolMap(b['acceptance']),
            protocolMap(b['approval']),
            predecessor,
            protocolMap(b['list']),
          );
          final next = protocolMap(b['list']);
          final who = await keys.publicDevice();
          final installed = (next['body']['devices'] as List).where(
            (d) => d['id'] == who['id'],
          );
          final own = row['proposal'];
          if (own != null &&
              (installed.length != 1 ||
                  installed.single['key_id'] != own['body']['key_id'] ||
                  installed.single['enc_key'] != own['body']['enc_key'])) {
            protocolFail('rotation_required');
          }
          if (s['list']['body']['epoch'] <= next['body']['epoch']) {
            await pinDeviceList(s, next, s['owner']);
            await keys.activate(next, s['owner']);
          }
          row['evidence'] = evidence;
          row['state'] = 'committed';
        });
        final row = (await store.readSnapshot())['r7Survivors'][id];
        if (row['state'] == 'cleanup') await _cleanup(id);
      });

  Future<void> _cleanup(String id) => traceAddAuto(
    AddAutoOperation.cleanup,
    AddAutoSide.survivor,
    () => store.transaction((s) async {
      final row = s['r7Survivors'][id];
      if (row['state'] == 'terminal') return;
      if (row['state'] != 'cleanup' || row['evidence'] == null) {
        protocolFail('erasure_pending');
      }
      await TrustedAddAuto.verifyTerminal(
        protocolMap(row['evidence']['body']['terminal']),
        protocolMap(row['start']),
        row['predecessor']['body']['connector']['sign_key'],
      );
      final authority = await keys.store.readSnapshot();
      final staged = authority['staged'];
      if (staged?['proposal']?['body']?['plan_id'] == id) {
        final body = protocolMap(staged['proposal']['body']);
        final p = row['start']['body'];
        TrustedAddAutoSession.match(body, {
          'binding': store.binding,
          'plan_id': id,
          'previous': p['predecessor_hash'],
          'next_epoch': p['next_epoch'],
        });
        final members = [
          s['list']['body']['connector'],
          ...s['list']['body']['devices'] as List,
        ];
        if (members.any(
          (d) =>
              d['key_id'] == body['key_id'] && d['enc_key'] == body['enc_key'],
        )) {
          // A verified winner's key may still await crash-safe activation.
          row['state'] = 'committed';
          return;
        }
        await keys.cancelRotation(id, onlyIfMatching: true);
      }
      await keys.retireAddCodeEvidence(id);
      row['state'] = 'terminal';
      if (s['normalProposal'] == id) s.remove('normalProposal');
      if (s['deviceChange']?['planId'] == id) s.remove('deviceChange');
    }),
  );
}

// SPDX-License-Identifier: MIT
import 'add_code_diagnostics.dart';
import 'add_code_relay.dart';
import 'add_code_session.dart';
import 'add_code_wire.dart';
import 'protocol/protocol.dart';
import 'protocol/trusted_add_code.dart';

/// Save the authenticated ordinary plan and signed binding before staging a key.
/// A notice alone cannot enter this path.
Future<bool> saveAddCodeSurvivorPlan(
  SecureProtocolStore store,
  Map<String, dynamic> plan,
) async {
  if (plan['plan_binding'] == null) return true;
  return store.transaction((s) async {
    final binding = protocolMap(plan['plan_binding']);
    final p = protocolMap(binding['body']);
    final list = protocolMap(s['list']);
    await TrustedAddCode.verifyMessage(
      'plan-binding',
      binding,
      list['body']['connector']['sign_key'],
    );
    AddCodeSession.correlate(p, {
      'binding': store.binding,
      'plan_id': plan['plan_id'],
      'predecessor_epoch': list['body']['epoch'],
      'predecessor_hash': s['listHash'],
      'next_epoch': plan['next_epoch'],
      'device': plan['added'],
    });
    if (plan['previous'] != s['listHash'] ||
        canonicalString(plan['remove']) != '[]') {
      protocolFail('scope_mismatch');
    }
    final terminal = s['addCodeTerminalPlans']?[plan['plan_id']];
    if (terminal != null) {
      await TrustedAddCode.verifyTerminalReceipt(
        protocolMap(terminal),
        binding,
        list['body']['connector']['sign_key'],
      );
      return false;
    }
    final records = protocolMap(s['addCodeSurvivors'] ?? <String, dynamic>{});
    final old = records[plan['plan_id']];
    if (old != null &&
        canonicalString(old['binding']) != canonicalString(binding)) {
      protocolFail('idempotency_conflict');
    }
    if (old != null &&
        {'cleanup', 'terminal', 'committed'}.contains(old['state'])) {
      return false;
    }
    records[plan['plan_id'] as String] ??= {
      'binding': binding,
      'predecessor': list,
      'plan': plan,
      'state': 'staging',
    };
    s['addCodeSurvivors'] = records;
    return true;
  });
}

/// A's authenticated terminal status supplies the same noncommit evidence as
/// the independent read channel. Journal cleanup before erasing staged keys so
/// interruption cannot leave an abandoned rotation blocking the next offer.
Future<void> settleAddCodeTerminal(
  SecureProtocolStore store,
  BindingKeys keys,
  Map<String, dynamic> terminal,
) async {
  try {
    await _settleAddCodeTerminal(store, keys, terminal);
  } on Object catch (error) {
    addCodeEvent(
      AddCodeOperation.reconcile,
      'terminal_unavailable',
      error: error,
    );
    rethrow;
  }
}

Future<void> _settleAddCodeTerminal(
  SecureProtocolStore store,
  BindingKeys keys,
  Map<String, dynamic> terminal,
) async {
  await store.transaction((s) async {
    await TrustedAddCode.verifyMessage(
      'terminal-receipt',
      terminal,
      s['list']['body']['connector']['sign_key'],
    );
    AddCodeSession.correlate(protocolMap(terminal['body']), {
      'binding': store.binding,
    });
    final epoch = s['list']['body']['epoch'] as int;
    final fences = protocolMap(
      s['addCodeTerminalPlans'] ?? <String, dynamic>{},
    );
    // A pinned successor already makes every older plan unstaggable. Keep the
    // remaining signed fences across fresh offers, including cancellation
    // before the first prepared plan reaches this device.
    fences.removeWhere(
      (_, receipt) => receipt['body']['predecessor_epoch'] < epoch,
    );
    if (terminal['body']['predecessor_epoch'] >= epoch) {
      for (final plan in terminal['body']['plans'] as List) {
        final id = plan['plan_id'] as String;
        final known = s['addCodeSurvivors']?[id];
        if (known != null) {
          await TrustedAddCode.verifyTerminalReceipt(
            terminal,
            protocolMap(known['binding']),
            known['predecessor']['body']['connector']['sign_key'],
          );
        }
        if (fences.length >= 128 && !fences.containsKey(id)) {
          protocolFail('limit_exceeded');
        }
        fences[id] = terminal;
      }
    }
    s['addCodeTerminalPlans'] = fences;
  });
  addCodeEvent(
    AddCodeOperation.reconcile,
    'terminal_fenced',
    count: (terminal['body']['plans'] as List).length,
  );
  final records =
      (await store.readSnapshot())['addCodeSurvivors'] as Map? ?? {};
  var count = 0;
  for (final id in records.keys.cast<String>()) {
    final row = protocolMap(records[id]);
    if (row['binding']['body']['pair_id'] != terminal['body']['pair_id'] ||
        {'terminal', 'committed'}.contains(row['state'])) {
      continue;
    }
    await TrustedAddCode.verifyTerminalReceipt(
      terminal,
      protocolMap(row['binding']),
      row['predecessor']['body']['connector']['sign_key'],
    );
    await store.transaction((s) async {
      s['addCodeSurvivors'][id]['terminal'] = terminal;
      s['addCodeSurvivors'][id]['state'] = 'cleanup';
    });
    await _cleanupAddCodeSurvivor(store, keys, id);
    count++;
  }
  addCodeEvent(AddCodeOperation.reconcile, 'terminal_settled', count: count);
}

Future<void> _cleanupAddCodeSurvivor(
  SecureProtocolStore store,
  BindingKeys keys,
  String id,
) async {
  // A committed key or newer active successor is never abandoned staging.
  await keys.cancelRotation(id, onlyIfMatching: true);
  await keys.retireAddCodeEvidence(id);
  await store.transaction((state) async {
    state['addCodeSurvivors'][id]['state'] = 'terminal';
    if (state['normalProposal'] == id) state.remove('normalProposal');
    if (state['deviceChange']?['planId'] == id) state.remove('deviceChange');
  });
}

/// Independent evidence never changes App cursors or authorizes a new plan.
final class AddCodeSurvivor {
  AddCodeSurvivor({
    required this.store,
    required this.keys,
    required this.relay,
  });
  final SecureProtocolStore store;
  final BindingKeys keys;
  final AddCodeRelay relay;

  Future<void> reconcile() async {
    try {
      final records =
          (await store.readSnapshot())['addCodeSurvivors'] as Map? ?? {};
      for (final id in records.keys.cast<String>()) {
        final row = protocolMap(records[id]);
        if (row['state'] == 'terminal' || row['state'] == 'committed') continue;
        if (row['state'] == 'cleanup') {
          await _cleanupAddCodeSurvivor(store, keys, id);
          continue;
        }
        final p = protocolMap(row['binding']['body']);
        final device = await keys.publicDevice();
        var signed = row['request'] as Map<String, dynamic>?;
        var recipient = await keys.recipient();
        final authority = await keys.store.readSnapshot();
        final staged = authority['staged'];
        final proposal = staged?['proposal'];
        final slot =
            signed?['body']?['recipient'] ??
            (proposal?['body']?['plan_id'] == id ? 'proposal' : 'predecessor');
        if (row['evidence'] == null &&
            authority['addCodeEvidenceKeys']?[id] != null) {
          recipient = await keys.addCodeEvidenceRecipient(id, slot);
        } else if (slot == 'proposal' &&
            row['evidence'] == null &&
            staged != null) {
          recipient = await keys.stagedRecipient(id);
        }
        if (signed == null) {
          final body = <String, dynamic>{
            for (final k in [
              'extension',
              'revision',
              'binding',
              'pair_id',
              'offer_hash',
              'plan_id',
              'predecessor_epoch',
              'predecessor_hash',
            ])
              k: p[k],
            'plan_binding_hash': await TrustedAddCode.hash(row['binding']),
            'device_id': device['id'],
            'request_id': hex(randomBytes(16)),
            'recipient': slot,
          };
          signed = {
            'body': body,
            'signature': hex(
              (await keys.sign(
                TrustedAddCode.signaturePayload(
                  'survivor-evidence-request',
                  body,
                ),
              )).bytes,
            ),
          };
          await store.transaction((s) async {
            s['addCodeSurvivors'][id]['request'] = signed;
          });
        }
        final evidence = row['evidence'] == null
            ? await _readEvidence(signed, recipient)
            : protocolMap(row['evidence']);
        if (evidence == null) continue;
        final connector =
            row['predecessor']['body']['connector']['sign_key'] as String;
        await TrustedAddCode.verifyMessage(
          'survivor-evidence-result',
          evidence,
          connector,
        );
        final body = protocolMap(evidence['body']);
        AddCodeSession.correlate(body, {'request': signed['body']});
        if (!{'pending', 'unavailable'}.contains(body['result'])) {
          AddCodeSession.correlate(body, {'plan_binding': row['binding']});
          if (body['result'] == 'noncommitted') {
            await TrustedAddCode.verifyTerminalReceipt(
              protocolMap(body['terminal']),
              protocolMap(row['binding']),
              connector,
            );
            await store.transaction((s) async {
              s['addCodeSurvivors'][id]['evidence'] = evidence;
              s['addCodeSurvivors'][id]['state'] = 'cleanup';
            });
            await _cleanupAddCodeSurvivor(store, keys, id);
          } else {
            final next = protocolMap(body['list']);
            await verifyDeviceList(
              next,
              row['predecessor']['body']['owner_key'],
              protocolMap(row['predecessor']),
            );
            await TrustedAddCode.verifyMessage(
              'commit-receipt',
              protocolMap(body['receipt']),
              connector,
            );
            AddCodeSession.correlate(protocolMap(body['receipt']['body']), {
              for (final k in [
                'extension',
                'revision',
                'binding',
                'pair_id',
                'offer_hash',
                'invitation_hash',
                'transcript_hash',
                'approval_hash',
                'b_confirmation_hash',
                'plan_id',
                'predecessor_epoch',
                'predecessor_hash',
              ])
                k: p[k],
              'plan_binding_hash': await TrustedAddCode.hash(row['binding']),
              'epoch': p['next_epoch'],
              'list_hash': await TrustedAddCode.hash(next),
              'device_id': p['device']['id'],
              'state': 'committed',
            });
            final self = (next['body']['devices'] as List).singleWhere(
              (d) => d['id'] == device['id'],
            );
            final retained = authority['addCodeEvidenceKeys']?[id]?['proposal'];
            if (retained != null &&
                (self['key_id'] != retained['keyId'] ||
                    self['enc_key'] != retained['public'])) {
              protocolFail('invalid_key');
            }
            // A subsequent revoke may already own staging while this older
            // add-code receipt settles. Only compare this plan's proposal.
            if (proposal?['body']?['plan_id'] == id &&
                (self['key_id'] != proposal['body']['key_id'] ||
                    self['enc_key'] != proposal['body']['enc_key'])) {
              protocolFail('invalid_key');
            }
            await store.transaction((s) async {
              if (s['list']['body']['epoch'] <= p['predecessor_epoch']) {
                await pinDeviceList(s, next, s['owner']);
              }
              s['addCodeSurvivors'][id]['evidence'] = evidence;
            });
            await keys.activatePinned(store);
            await keys.retireAddCodeEvidence(id);
            await store.transaction((s) async {
              s['addCodeSurvivors'][id]['state'] = 'committed';
            });
          }
        }
        await store.transaction((s) async {
          s['addCodeSurvivors'][id].remove('request');
        });
      }
      addCodeEvent(AddCodeOperation.reconcile, 'survivors_ok');
    } on Object catch (error) {
      addCodeEvent(
        AddCodeOperation.reconcile,
        'survivors_unavailable',
        error: error,
      );
      rethrow;
    }
  }

  Future<Map<String, dynamic>?> _readEvidence(
    Map<String, dynamic> signed,
    HpkeRecipient recipient,
  ) async {
    final response = await relay.terminal(store.binding, signed);
    if (response['type'] == 'add_code_read_pending') return null;
    final ctx = await TrustedAddCode.survivorHpkeContext(signed);
    return unpadAddCode(
      await hpkeOpen(
        recipient,
        unhex(response['enc']),
        ctx['info']!,
        ctx['aad']!,
        unhex(response['ciphertext']),
      ),
      65536,
    );
  }
}

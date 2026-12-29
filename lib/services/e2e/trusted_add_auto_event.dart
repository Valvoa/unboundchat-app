// SPDX-License-Identifier: MIT
import 'protocol/protocol.dart';
import 'protocol/trusted_add_auto.dart';
import 'protocol/trusted_add_auto_adapter.dart';

/// Historical event verification cannot install membership or clear rejection.
/// Call inside the same protected transaction as ordinary stream admission.
abstract final class TrustedAddAutoEvent {
  static Future<bool> receive(
    Map<String, dynamic> state,
    Map<String, dynamic> app, {
    required String sender,
    required String endpoint,
  }) async {
    exact(app, ['kind', 'operation', 'request_id', 'scope', 'body', 'preview']);
    requireHex(app['request_id'], 16);
    if (app['kind'] != 'app_v3' ||
        app['operation'] != 'trusted_add_auto_device_added' ||
        app['scope'] != null ||
        app['preview'] != null) {
      protocolFail('invalid_shape');
    }
    final accepted = state['r7AcceptedIdentity'];
    final members = (state['list']['body']['devices'] as List).where(
      (d) => d['id'] == endpoint,
    );
    if (sender != state['list']['body']['connector']['id'] ||
        accepted is! Map ||
        members.length != 1 ||
        accepted['endpoint'] != endpoint ||
        accepted['sign_key'] != members.single['sign_key']) {
      protocolFail('upgrade_required');
    }
    return project(state, protocolMap(app['body']), ordinary: true);
  }

  /// Receipt-first installation shares the logical key and signed-event hash;
  /// the first ordinary delivery fills its body hash without another projection.
  static Future<bool> project(
    Map<String, dynamic> state,
    Map<String, dynamic> body, {
    required bool ordinary,
  }) async {
    TrustedAddAutoAdapter.checkAppBody('trusted_add_auto_device_added', body);
    final request = protocolMap(body['request']);
    final r = protocolMap(request['body']);
    final receipt = protocolMap(body['receipt']);
    final rb = protocolMap(receipt['body']);
    final chain = (state['r7VerifiedLists'] as List? ?? [])
        .map(protocolMap)
        .toList();
    if (chain.isEmpty) protocolFail('scope_mismatch');
    Map<String, dynamic>? previous;
    for (final list in chain) {
      await verifyDeviceList(list, state['owner'], previous);
      previous = list;
    }
    if (await TrustedAddAuto.hash(chain.last) != state['listHash']) {
      protocolFail('scope_mismatch');
    }
    final epoch = r['predecessor_epoch'] as int;
    if (epoch < 1 || epoch >= chain.length) protocolFail('scope_mismatch');
    final predecessor = chain[epoch - 1], successor = chain[epoch];
    final old = protocolMap(predecessor['body']);
    await TrustedAddAuto.verifyMessage(
      'offer-request',
      request,
      state['owner'],
    );
    _match(r, {
      'binding': old['binding'],
      'owner_key': state['owner'],
      'predecessor_hash': await TrustedAddAuto.hash(predecessor),
    });
    if (!(old['devices'] as List).any(
      (d) => d['id'] == r['requester'] && d['admin'] == true,
    )) {
      protocolFail('invalid_signature');
    }
    // Historical verification checks the original interval, without re-opening
    // its mutation lifetime or granting a fresh elapsed-time witness.
    TrustedAddAuto.lifetime(r, r['issued'], self: true);
    _match(rb, {
      ...TrustedAddAuto.mode,
      'group_id': r['group_id'],
      'binding': r['binding'],
      'predecessor_epoch': epoch,
      'predecessor_hash': r['predecessor_hash'],
      'expires': r['expires'],
      'epoch': epoch + 1,
      'list_hash': await TrustedAddAuto.hash(successor),
      'state': 'committed',
    });
    final before = [old['connector'], ...old['devices'] as List];
    final next = protocolMap(successor['body']);
    final after = [next['connector'], ...next['devices'] as List];
    if (after.length != before.length + 1 ||
        before.any((d) => d['id'] == rb['device']['id']) ||
        canonicalString(next['connector']['admin']) !=
            canonicalString(old['connector']['admin'])) {
      protocolFail('scope_mismatch');
    }
    for (final member in before) {
      final matches = after.where((d) => d['id'] == member['id']);
      if (matches.length != 1 ||
          matches.single['sign_key'] != member['sign_key'] ||
          matches.single['admin'] != member['admin']) {
        protocolFail('scope_mismatch');
      }
    }
    final added = after.where((d) => d['id'] == rb['device']['id']);
    if (added.length != 1 ||
        canonicalString(added.single) != canonicalString(rb['device'])) {
      protocolFail('scope_mismatch');
    }
    await TrustedAddAuto.verifyEvent(
      protocolMap(body['event']),
      protocolMap(body['metadata']),
      protocolMap(body['label']),
      receipt,
      r['requester'],
      r['issued'],
      old['connector']['sign_key'],
    );
    final eventHash = await TrustedAddAuto.hash(body['event']);
    final bodyHash = ordinary ? await TrustedAddAuto.hash(body) : null;
    final key = '${r['binding']}:${r['group_id']}:${rb['epoch']}';
    final events = Map<String, dynamic>.from(state['r7Events'] as Map? ?? {});
    final saved = events[key];
    if (saved != null) {
      if (saved['eventHash'] != eventHash ||
          bodyHash != null &&
              saved['bodyHash'] != null &&
              saved['bodyHash'] != bodyHash) {
        protocolFail('idempotency_conflict');
      }
      if (bodyHash != null) {
        saved['bodyHash'] = bodyHash;
        saved['body'] = body;
      }
      state['r7Events'] = events;
      return false;
    }
    // No TTL or pruning: protected-record capacity refuses further admission.
    events[key] = {'eventHash': eventHash, 'bodyHash': bodyHash, 'body': body};
    state['r7Events'] = events;
    final profiles = Map<String, dynamic>.from(
      state['r7DeviceMetadata'] as Map? ?? {},
    );
    profiles[rb['device']['id']] = body['metadata'];
    state['r7DeviceMetadata'] = profiles;
    return true;
  }

  static void _match(
    Map<String, dynamic> actual,
    Map<String, dynamic> expected,
  ) {
    for (final e in expected.entries) {
      if (canonicalString(actual[e.key]) != canonicalString(e.value)) {
        protocolFail('scope_mismatch');
      }
    }
  }
}

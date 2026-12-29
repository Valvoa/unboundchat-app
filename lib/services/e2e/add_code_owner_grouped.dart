// SPDX-License-Identifier: MIT
part of 'add_code_owner.dart';

/// A grouped r6 winner uses the existing SAS owner, never r7 approval or a
/// newly issued legacy offer. Only the protected, verified publication may
/// supply this continuation and its original local elapsed-time witness.
extension GroupedAddCodeOwner on AddCodeOwner {
  Future<void> resumeGroupedSibling(
    String group,
    AddCodeDeadline deadline,
  ) async {
    await store.transaction((s) async {
      final op = protocolMap(s['addAuto']);
      if (op['group'] != group || op['owner'] != true) {
        protocolFail('intent_invalidated');
      }
      final existing = s['addCodeOwner'];
      if (existing != null) {
        if (existing['group_id'] != group) protocolFail('work_busy');
        return;
      }
      deadline.requireLive();
      if (op['intent'] != op['generation'] ||
          op['fence'] != null ||
          op['creationDisabled'] == true ||
          store.isAddAutoRejected(group) ||
          store.isAddAutoCreationDisabled(group) ||
          op['stored'] == null ||
          op['ready'] == null) {
        protocolFail('intent_invalidated');
      }
      final bundle = protocolMap(op['bundle']);
      final signed = protocolMap(op['creation']['r6_request']);
      final request = protocolMap(signed['body']);
      s['addCodeOwner'] = {
        'group_id': group,
        'request': {'request': request, 'owner_signature': signed['signature']},
        'code': op['code'],
        'predecessor': (op['chain'] as List).last,
        'offer': bundle['r6_offer'],
        'ticket': bundle['r6_ticket'],
        'record': op['put']['r6_record'],
        'recordHash': op['recordHashes']['r6_record_hash'],
        'state': 'offered',
        'statusReads': op['statusReads'] ?? 0,
        if (op['statusReadBudget'] != null)
          'statusReadBudget': op['statusReadBudget'],
      };
      s['addCodeCreation'] = {
        'id': request['clientActionId'],
        'attempts': 1,
        'issued': op['issued'],
        'expires': op['expires'],
      };
      op['selectedRevision'] = 6;
    });
    _deadline = deadline;
    await start();
  }

  /// Retire a verified grouped outcome without creating an ungrouped offer.
  Future<void> retireGroupedSibling(String group) async {
    await _reconciliation;
    final saved = await _saved();
    if (saved['group_id'] != group || saved['state'] != 'terminal') {
      protocolFail('work_busy');
    }
    if (saved['cleanupPending'] == true) {
      await _cleanup(saved);
      if ((await _saved())['cleanupPending'] == true) protocolFail('work_busy');
    }
    await _archiveOwner();
    await store.transaction((s) async => s.remove('addCodeCreation'));
    await close();
  }

  void _settleGroupedSibling(Map<String, dynamic> s) {
    final child = s['addCodeOwner'];
    final parent = s['addAuto'];
    if (child?['group_id'] == null || parent?['group'] != child['group_id']) {
      return;
    }
    parent['state'] = 'legacy_terminal';
    parent['intent'] = null;
    for (final key in [
      'code',
      'ticket',
      'packet',
      'bundle',
      'result',
      'offer',
      'put',
      'nonce',
    ]) {
      parent.remove(key);
    }
  }
}

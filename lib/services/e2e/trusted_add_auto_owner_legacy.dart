// SPDX-License-Identifier: MIT
part of 'trusted_add_auto_owner.dart';

extension _TrustedAddAutoLegacy on TrustedAddAutoOwner {
  Future<bool> _legacyWinner(
    Map<String, dynamic> op, {
    bool urgent = false,
  }) async {
    if (legacy == null || op['authorization'] != null) return false;
    final admitted = await store.transaction(
      (s) async => trustedAddAutoEvidenceReader.take(
        s,
        {
          'body': {
            'device_id': op['creation']['request']['body']['requester'],
            'group_id': op['group'],
          },
        },
        'owner',
        idle: !urgent,
        idleInterval: const Duration(seconds: 25),
      ),
    );
    if (!admitted) return false;
    final bundle = protocolMap(op['bundle']);
    final id = hex(randomBytes(16));
    final status = await request('trusted_add_status', {
      'clientActionId': id,
      'pair_id':
          bundle['r6_offer']['body']['invitation']['body']['qr']['pair_id'],
      'offer_hash': await TrustedAddCode.hash(bundle['r6_offer']),
    }, id);
    // C's ordinary authenticated result chooses only this saved sibling. The
    // existing owner then independently verifies every proof and both human
    // comparisons before it can sign a legacy approval.
    if (status['proof'] == null) return false;
    TrustedAddAutoSession.match(status, {
      'pair_id':
          bundle['r6_offer']['body']['invitation']['body']['qr']['pair_id'],
      'offer_hash': await TrustedAddCode.hash(bundle['r6_offer']),
    });
    await _resumeLegacy((await _op())!);
    return true;
  }

  Future<void> _resumeLegacy(Map<String, dynamic> op) async {
    if (legacy == null) protocolFail('upgrade_required');
    _refresh?.close();
    _usingLegacy = true;
    legacy!.setForeground(_foreground);
    legacy!.onChanged = () => onChanged();
    await legacy!.resumeGroupedSibling(
      op['group'],
      AddCodeDeadline.recover(
        '${session.deadlineNamespace}_${op['group']}',
        op['expires'],
        now,
      ),
    );
    onChanged();
  }
}

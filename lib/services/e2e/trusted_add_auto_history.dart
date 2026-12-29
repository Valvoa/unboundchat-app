// SPDX-License-Identifier: MIT
import 'trusted_add_auto_evidence_reader.dart';
import 'protocol/protocol.dart';
import 'trusted_add_auto_diagnostics.dart';
import 'trusted_add_auto_session.dart';
import 'trusted_add_auto_wire.dart';

/// A replacement foreground never inherits an older rejection or read cursor.
/// Rejected owner history has lifetime signed reads but no installation rights.
Future<void> reconcileAddAutoOwnerHistory({
  required SecureProtocolStore store,
  required BindingKeys keys,
  required Future<Map<String, dynamic>> Function(Map<String, dynamic>) fetch,
}) => traceAddAuto(AddAutoOperation.read, AddAutoSide.owner, () async {
  final history = (await store.readSnapshot())['r7OwnerHistory'] as Map? ?? {};
  var handled = 0;
  for (final group in history.keys.cast<String>()) {
    final op = protocolMap(history[group]);
    if (op['fence'] == null ||
        [
          'paired',
          'noncommitted',
          'rejected_commit',
          'legacy_terminal',
          'membership_superseded',
        ].contains(op['state'])) {
      continue;
    }
    if (handled++ >= 2) break;
    final session = TrustedAddAutoSession(
      store: store,
      owner: true,
      archivedOwnerGroup: group,
      sign: (b) => keys.sign(b, owner: true),
      signEndpoint: keys.sign,
      now: () => DateTime.now().millisecondsSinceEpoch,
    );
    final generation = (op['generation'] as int) - 1;
    final request = await session.evidenceRequest(generation);
    final evidence = await trustedAddAutoEvidenceReader.read(
      store: store,
      request: request,
      side: 'owner',
      idle: true,
      idleInterval: const Duration(seconds: 25),
      fetch: () async => openTrustedAddAutoEvidence(
        request,
        await fetch(request),
        recipient: await keys.addCodeEvidenceRecipient(
          request['body']['plan_id'] ?? group,
          request['body']['recipient'],
        ),
        connectorSign: op['chain'].last['body']['connector']['sign_key'],
      ),
    );
    if (evidence != null) await session.evidence(evidence, generation);
  }
});

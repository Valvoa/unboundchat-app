// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import '../../../core/async/bounded.dart';
import '../../../core/config/interaction_budgets.dart';
import '../../../services/e2e/protocol/protocol.dart';
import '../../../services/logging/log_events.dart';
import 'pairing_controller.dart';

/// Wire adapter sends only sealed Pair frames, never the QR or its secret.
abstract interface class PairingExchange {
  Future<Map<String, dynamic>> challenge(Map<String, dynamic> hello);
  Future<void> proof(Map<String, dynamic> proof);

  /// Waits for trusted console approval. Candidate is owner-signed via callback.
  Future<Map<String, dynamic>> confirm(
    Map<String, dynamic> confirmation,
    Future<Map<String, dynamic>> Function(Map<String, dynamic>) signCandidate,
  );

  /// Verified public predecessors, genesis first, for an add to an existing list.
  List<Map<String, dynamic>> get chain;
  Future<void> close();
}

/// One profile's authority. Keys must be unique to this binding, never shared.
final class PairingAuthority {
  PairingAuthority({
    required this.session,
    required this.device,
    required this.ownerKey,
    required this.exchange,
    this.ownerSign,
    this.onPaired,
    this.beforeConfirm,
    this.prepareTrustedAdd,
  });
  final PairingSession session;
  final Map<String, dynamic> device;
  final String ownerKey;
  final PairingExchange exchange;
  final Future<Signature> Function(List<int>)? ownerSign;
  final Future<void> Function()? onPaired;
  final Future<void> Function()? beforeConfirm;
  final Future<void> Function(Map<String, dynamic>)? prepareTrustedAdd;
}

/// Bridges protected protocol state to UI state without exposing QR secrets.
final class ProtocolPairingActions implements PairingActions {
  ProtocolPairingActions({
    this.authorityForBinding,
    this.authorityForQr,
    int Function()? now,
  }) : now = now ?? (() => DateTime.now().millisecondsSinceEpoch) {
    if (authorityForBinding == null && authorityForQr == null) {
      throw ArgumentError('Pairing authority required');
    }
  }
  final Future<PairingAuthority> Function(String binding)? authorityForBinding;
  final Future<PairingAuthority> Function(Map<String, dynamic> qr)?
  authorityForQr;
  final int Function() now;
  PairingAuthority? _authority;
  bool _cancelled = false;

  Future<T> _exchange<T>(Future<T> Function() action) => bounded(
    Future<T>.sync(action),
    within: InteractionBudgets.network,
    onTimeout: LogEvents.performanceBoundedOperationFailed,
  );

  @override
  Future<PairingComparison> start(String qrText, String? binding) async {
    final bytes = utf8.encode(qrText);
    final raw = protocolMap(parseCanonical(bytes, maxBytes: 12288));
    final invitation = raw.containsKey('body')
        ? await parseTrustedAddInvitation(bytes, now())
        : null;
    final qr = invitation == null
        ? parsePairingQr(bytes, now())
        : protocolMap(invitation['body']['qr']);
    if (binding != null && binding != qr['binding']) {
      protocolFail('invalid_shape');
    }
    final a = authorityForQr == null
        ? await authorityForBinding!(qr['binding'] as String)
        : await authorityForQr!(invitation ?? qr);
    _authority = a;
    await _checkActive(a);
    await a.session.expire();
    if (invitation != null &&
        (a.ownerKey != invitation['body']['owner_key'] ||
            a.device['admin'] != invitation['body']['admin'] ||
            a.prepareTrustedAdd == null ||
            a.ownerSign != null)) {
      protocolFail('untrusted_signer');
    }
    await a.session.begin(canonical(qr), a.device, a.ownerKey);
    if (invitation != null) {
      await _exchange(() => a.prepareTrustedAdd!(invitation));
      await verifyTrustedAddChain(invitation, a.exchange.chain);
    }
    await _checkActive(a);
    final challenge = await _exchange(
      () async => a.exchange.challenge(await a.session.hello()),
    );
    await _checkActive(a);
    final result = await a.session.challenge(challenge);
    await _exchange(() => a.exchange.proof(protocolMap(result['proof'])));
    await _checkActive(a);
    return PairingComparison(
      binding: qr['binding'] as String,
      sas: result['sas'] as String,
      fingerprint: result['fingerprint'] as String,
      expires: DateTime.fromMillisecondsSinceEpoch(qr['expires'] as int),
    );
  }

  @override
  Future<void> confirm() async {
    final a = _authority;
    if (a == null) protocolFail('pair_used');
    final confirmation = await a.session.confirm();
    // Discovery must be durable before releasing consent to the connector.
    await a.beforeConfirm?.call();
    await _checkActive(a);
    // The exchange bounds individual reads; the session owns the offer deadline.
    final result = await a.exchange.confirm(confirmation, (candidate) {
      final ownerSign = a.ownerSign;
      if (ownerSign == null) protocolFail('untrusted_signer');
      return a.session.signGenesisCandidate(candidate, ownerSign);
    });
    await _checkActive(a);
    await a.session.acceptResult(result, chain: a.exchange.chain);
    await a.onPaired?.call();
    await boundedOr<void>(
      Future<void>.sync(a.exchange.close),
      fallback: null,
      within: InteractionBudgets.network,
      onFailure: LogEvents.performanceBoundedOperationFailed,
    );
  }

  Future<void> _checkActive(PairingAuthority a) async {
    if (!_cancelled) return;
    try {
      await a.session.cancel();
    } finally {
      await _exchange(a.exchange.close);
    }
    throw StateError('Pairing cancelled');
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    final a = _authority;
    if (a == null) return;
    // Local erasure happens even when the network is unavailable.
    try {
      await a.session.cancel();
    } finally {
      // Owner retirement can fence storage before a pending socket is closed.
      await _exchange(a.exchange.close);
    }
  }
}

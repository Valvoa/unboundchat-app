// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/e2e/add_code_deadline.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';

final class MatrixFailure implements Exception {
  MatrixFailure(this.invariant, this.code);
  final String invariant, code;
}

/// A showing owner alone cannot prove that redemption reached durable storage.
void requireMatrixPendingTicket(Map<String, dynamic> snapshot) {
  final joining = snapshot['joining'];
  final packet = joining is Map ? joining['packet'] : null;
  if (joining is! Map ||
      joining['ticket'] is! Map ||
      packet is! Map ||
      packet['header'] is! Map ||
      packet['enc'] is! String ||
      (packet['enc'] as String).isEmpty ||
      packet['ciphertext'] is! String ||
      (packet['ciphertext'] as String).isEmpty ||
      joining['offer'] != null ||
      joining['terminal'] == true ||
      joining['rejection'] != null) {
    throw MatrixFailure('setup', 'pending_ticket_boundary_unavailable');
  }
}

/// Both apps share a VM, so global lifecycle invalidation would kill the live
/// peer's consent too. Locate only the restarting app's cached witness using
/// its durable operation key. complete() irreversibly zeros that witness; it
/// does not modify the journal, mark an outcome, or grant new consent.
Future<void> invalidateMatrixWitness(
  Map<String, dynamic> snapshot, {
  required bool owner,
}) async {
  final saved = snapshot[owner ? 'addCodeCreation' : 'joining'];
  if (saved is! Map) {
    throw MatrixFailure('setup', 'restart_witness_unavailable');
  }
  if (saved['terminal'] == true) return;
  final ticket = owner ? saved : saved['ticket'];
  if (ticket is! Map ||
      ticket['expires'] is! int ||
      (owner && ticket['id'] is! String)) {
    throw MatrixFailure('setup', 'restart_witness_unavailable');
  }
  final operation = owner
      ? ticket['id'] as String
      : await TrustedAddCode.hash(protocolMap(ticket));
  AddCodeDeadline.recover(
    operation,
    ticket['expires'] as int,
    () => DateTime.now().millisecondsSinceEpoch,
  ).complete();
}

/// Freeze the observation before post-outcome runtime activation or probes.
final class MatrixOutcomeClock {
  MatrixOutcomeClock(this.now);
  final int Function() now;
  int lastActionMs = 0;
  int? terminalObservedMs;

  void action() {
    lastActionMs = now();
    terminalObservedMs = null;
  }

  void observeTerminal() => terminalObservedMs ??= now();

  bool within(int boundMs) =>
      (terminalObservedMs ?? now()) - lastActionMs <= boundMs;
}

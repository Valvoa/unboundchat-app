// SPDX-License-Identifier: MIT
import 'add_code_diagnostics.dart';
import 'protocol/protocol.dart';
import 'protocol/trusted_add_code.dart';

/// A durable submission handle; the full code never enters the budget record.
final class AddCodeSubmission {
  const AddCodeSubmission({required this.id, required this.locator});
  final String id, locator;
}

/// Known terminal outcomes only. Pending/timeout must keep the saved attempt.
enum AddCodeSubmissionOutcome { completed, unsuccessful, cancelled }

/// Protected B submission accounting, shared by every flow entry point. Retries
/// of one uncertain ticket request are not completed unsuccessful submissions.
final class AddCodeBudget {
  AddCodeBudget({required this.store, int Function()? now})
    : now = now ?? (() => DateTime.now().millisecondsSinceEpoch);

  final SecureProtocolStore store;
  final int Function() now;

  /// Validates the checksum before consuming a local submission slot. Locators
  /// have only 1,024 possible values, bounding the protected failure index.
  Future<AddCodeSubmission> submit(String input) async {
    final operationId = nextAddCodeOperationId();
    try {
      final locator = (await TrustedAddCode.parse(input))['locator']!;
      final submission = await store.transaction((state) async {
        final budget = _budget(state);
        if (budget['active'] != null) protocolFail('work_busy');
        final time = _time(budget);
        final attempts = List<int>.from(budget['attempts'] as List? ?? [])
          ..removeWhere((t) => time - t >= 60000);
        final locators = protocolMap(budget['locators'] ?? <String, dynamic>{});
        final entry = protocolMap(locators[locator] ?? <String, dynamic>{});
        if (attempts.length >= 5 || time < (entry['pauseUntil'] as int? ?? 0)) {
          protocolFail('limit_exceeded');
        }
        attempts.add(time);
        budget['attempts'] = attempts;
        budget['locators'] = locators;
        final id = hex(randomBytes(16));
        budget['active'] = {'id': id, 'locator': locator};
        state['addCodeBudget'] = budget;
        return AddCodeSubmission(id: id, locator: locator);
      });
      addCodeEvent(
        AddCodeOperation.fetch,
        'submission_admitted',
        operationId: operationId,
      );
      return submission;
    } on Object catch (error) {
      addCodeEvent(
        AddCodeOperation.fetch,
        'submission_blocked',
        error: error,
        operationId: operationId,
      );
      rethrow;
    }
  }

  /// Reconnection/restart reuses the active slot without refilling or charging
  /// it again. The enclosing flow separately retains the exact ticket packet.
  Future<AddCodeSubmission?> pending() async {
    try {
      final record = await store.readRecord();
      final active = record.snapshot?['addCodeBudget']?['active'];
      return active == null
          ? null
          : AddCodeSubmission(
              id: active['id'] as String,
              locator: active['locator'] as String,
            );
    } on Object catch (error) {
      addCodeEvent(AddCodeOperation.fetch, 'budget_unavailable', error: error);
      rethrow;
    }
  }

  /// The joiner calls this only while holding its submission lock. A ticket
  /// mutation cannot be sent before its joining journal exists, so an orphan
  /// has no unknown remote outcome. Keep its rate charge and prior failures.
  Future<void> recoverOrphan() async {
    if (await pending() == null) return;
    try {
      final recovered = await store.transaction((state) async {
        if (state['joining'] != null) return false;
        final budget = _budget(state);
        final active = budget['active'];
        if (active == null) return false;
        budget['lastCompleted'] = active['id'];
        budget.remove('active');
        state['addCodeBudget'] = budget;
        return true;
      });
      if (recovered) {
        addCodeEvent(AddCodeOperation.fetch, 'submission_orphan_recovered');
      }
    } on Object catch (error) {
      addCodeEvent(AddCodeOperation.fetch, 'budget_unavailable', error: error);
      rethrow;
    }
  }

  /// Completes the exact slot once. Candidate failures count once per bucket;
  /// cancellation and confirmed success never count as a wrong-code attempt.
  /// The flow must persist its cancellation fence before releasing that slot.
  Future<void> finish(
    AddCodeSubmission submission,
    AddCodeSubmissionOutcome outcome,
  ) async {
    final operationId = nextAddCodeOperationId();
    try {
      await store.transaction((state) async {
        final budget = _budget(state);
        final active = budget['active'];
        if (active == null && budget['lastCompleted'] == submission.id) return;
        if (active == null ||
            active['id'] != submission.id ||
            active['locator'] != submission.locator) {
          protocolFail('pair_used');
        }
        final time = _time(budget);
        if (outcome == AddCodeSubmissionOutcome.unsuccessful) {
          final locators = protocolMap(
            budget['locators'] ?? <String, dynamic>{},
          );
          final entry = protocolMap(
            locators[submission.locator] ?? <String, dynamic>{},
          );
          final oldPause = entry['pauseUntil'] as int?;
          if (oldPause != null && time >= oldPause) {
            entry['failures'] = 1;
            entry.remove('pauseUntil');
          } else {
            entry['failures'] = (entry['failures'] as int? ?? 0) + 1;
            if (entry['failures'] >= 3 && oldPause == null) {
              entry['pauseUntil'] = time + 60000;
            }
          }
          locators[submission.locator] = entry;
          budget['locators'] = locators;
        }
        budget.remove('active');
        budget['lastCompleted'] = submission.id;
        state['addCodeBudget'] = budget;
      });
      addCodeEvent(
        AddCodeOperation.fetch,
        'submission_finished',
        operationId: operationId,
      );
    } on Object catch (error) {
      addCodeEvent(
        AddCodeOperation.fetch,
        'budget_unavailable',
        error: error,
        operationId: operationId,
      );
      rethrow;
    }
  }

  Map<String, dynamic> _budget(Map<String, dynamic> state) =>
      protocolMap(state['addCodeBudget'] ?? <String, dynamic>{});

  int _time(Map<String, dynamic> budget) {
    final wall = now();
    final highWater = budget['highWater'] as int? ?? wall;
    final time = wall < highWater ? highWater : wall;
    budget['highWater'] = time;
    return time;
  }
}

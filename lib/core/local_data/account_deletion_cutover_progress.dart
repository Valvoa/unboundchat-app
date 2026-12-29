// SPDX-License-Identifier: MIT
import 'account_deletion.dart';
import 'local_data_identity.dart';

/// Settlement receipts retained by one serialized deletion and its retries.
final class AccountDeletionCutoverProgress {
  /// [confirmedRemoteIntent] returns the intent whose server deletion is
  /// confirmed, or null. Without it the cutover never reads [intents].
  AccountDeletionCutoverProgress({
    this.confirmedRemoteIntent,
    required this.intents,
    this.intentReadBudget,
  });

  final LocalDataAccountErasureIntent? Function()? confirmedRemoteIntent;
  final LocalDataAccountErasureIntentPersistence intents;
  final Duration? intentReadBudget;

  /// The intent whose server deletion is confirmed. Once set, every later
  /// irreversible step first checks that the stored intent is still this one.
  LocalDataAccountErasureIntent? confirmedIntent;
  bool quiesced = false;
  bool remoteDeleted = false;
  bool authStorageCleared = false;
  bool activeDataErased = false;
  bool databaseClosed = false;
  bool closedDatabaseErased = false;
  bool deletionFinalized = false;
  bool identityActivated = false;
  bool syncConfirmationActivated = false;

  /// Takes [confirmedIntent] from [confirmedRemoteIntent] once the server
  /// deletion is confirmed, after checking the stored intent still matches
  /// it. Runs on every pass until it succeeds, so a Retry after a failed pin
  /// read takes the pin before any erase. Returns whether the pin was taken
  /// now.
  /// [requireCurrent] runs after the reread, before the pin is taken.
  Future<bool> pinConfirmedIntent(void Function() requireCurrent) async {
    if (!remoteDeleted || confirmedIntent != null) return false;
    final intent = confirmedRemoteIntent?.call();
    if (intent == null) return false;
    await recheckAccountDeletionIntent(
      intents,
      intent,
      'remote_send',
      logUnchanged: true,
      readBudget: intentReadBudget,
    );
    requireCurrent();
    confirmedIntent = intent;
    return true;
  }

  /// Rereads the durable intent before [step] under [confirmedIntent], then
  /// runs [requireCurrent]. With no pin it does neither. See
  /// [recheckAccountDeletionIntent].
  Future<void> recheckIntent(
    String step,
    void Function() requireCurrent,
  ) async {
    if (confirmedIntent == null) return;
    await recheckAccountDeletionIntent(
      intents,
      confirmedIntent,
      step,
      readBudget: intentReadBudget,
    );
    requireCurrent();
  }
}

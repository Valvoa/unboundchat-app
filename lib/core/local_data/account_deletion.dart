// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../async/bounded.dart';
import '../errors/exceptions.dart';
import 'local_data_identity.dart';

enum RemoteAccountDeletionPausedReason {
  inventoryUnqualified,
  automaticRetriesExhausted,
}

/// The server has durably started deletion but is still quiescing or cleaning
/// a bounded batch. The persisted capability must be retained and local data
/// must remain untouched until a later call confirms terminal completion.
final class RemoteAccountDeletionPending
    with LoggableError
    implements Exception {
  const RemoteAccountDeletionPending({
    this.retryDelay = defaultRetryDelay,
    this.retryable = true,
    this.pausedReason,
  });

  static const defaultRetryDelay = Duration(seconds: 5);
  final Duration retryDelay;
  final bool retryable;
  final RemoteAccountDeletionPausedReason? pausedReason;

  @override
  String get errorCode => AppErrorCode.remoteAccountDeletionPending;
}

/// A deletion failure whose code survives release obfuscation.
final class AccountDeletionException with LoggableError implements Exception {
  const AccountDeletionException(this.errorCode);

  @override
  final String errorCode;
}

/// Unknown failures retain a fixed category instead of an obfuscated type name.
String accountDeletionErrorCode(Object error) => error is LoggableError
    ? error.errorCode
    : AppErrorCode.accountDeletionFailed;

/// How the durable deletion intent differs from the intent a cutover sent.
enum AccountDeletionIntentState {
  absent('absent'),
  otherAccount('other_account'),
  replaced('replaced'),
  unreadable('unreadable'),
  timedOut('timed_out');

  const AccountDeletionIntentState(this.logToken);

  /// Stable log token; enum names do not survive obfuscation.
  final String logToken;

  bool get isUnavailable => this == unreadable || this == timedOut;
}

/// The durable deletion intent changed before an irreversible cutover step.
/// The cutover stops there and keeps whatever intent is now stored.
final class AccountDeletionIntentChanged
    with LoggableError
    implements Exception {
  const AccountDeletionIntentChanged({required this.step, required this.state});

  /// Log token of the step that was about to run.
  final String step;
  final AccountDeletionIntentState state;

  @override
  String get errorCode => AppErrorCode.localAccountDeletionCutoverFailed;

  /// Carried into the cutover's failed event.
  @override
  Map<String, LogValue> get fields => {
    'step': LogValue.token(step),
    'intentState': LogValue.token(state.logToken),
  };
}

/// Rereads the durable deletion intent and compares it with [pin], the intent
/// this cutover sent. Returns null while [pin] is still the stored intent.
/// A live [readBudget] bounds the read alone, so a late reply cannot admit
/// the surrounding operation.
Future<AccountDeletionIntentState?> readAccountDeletionIntentState(
  LocalDataAccountErasureIntentPersistence persistence,
  LocalDataAccountErasureIntent pin, {
  Duration? readBudget,
}) async {
  final LocalDataAccountErasureIntent? stored;
  try {
    final read = persistence.read(mayBeAbandoned: readBudget != null);
    stored = await (readBudget == null
        ? read
        : bounded(
            read,
            within: readBudget,
            onTimeout: LogEvents.storageSecureStorageReadTimedOut,
            reportError: (error, elapsed) {
              // The storage adapter and cutover own ordinary read failures.
              if (error is TimeoutException) {
                AppLogger.instance.event(
                  LogEvents.storageSecureStorageReadTimedOut,
                  fields: {
                    'operation': LogValue.token('read'),
                    'slotKind': LogValue.token('account_erasure_intent'),
                    'elapsedMs': LogValue.elapsed(elapsed),
                    'errorCode': LogValue.errorCode(
                      AppErrorCode.secureStorageReadTimedOut,
                    ),
                  },
                );
              }
            },
          ));
    // log-hygiene: ignore The cutover reports this outcome with its exact step.
  } on TimeoutException {
    return readBudget == null
        ? AccountDeletionIntentState.unreadable
        : AccountDeletionIntentState.timedOut;
    // log-hygiene: ignore SharedSecureStorage logs platform read failures; the cutover also reports unreadable records by step.
  } on Object {
    return AccountDeletionIntentState.unreadable;
  }
  if (stored == null) return AccountDeletionIntentState.absent;
  if (stored == pin) return null;
  return stored.identity == pin.identity
      ? AccountDeletionIntentState.replaced
      : AccountDeletionIntentState.otherAccount;
}

/// Records what a reread of the durable intent found before [step].
void logAccountDeletionIntentRecheck(String step, String intentState) {
  AppLogger.instance.event(
    LogEvents.storageAccountDeletionCutoverProgress,
    fields: {
      'stage': LogValue.token('intent_recheck'),
      'step': LogValue.token(step),
      'intentState': LogValue.token(intentState),
    },
  );
}

/// Rereads the durable intent before an irreversible [step] under [pin], the
/// intent whose server deletion is confirmed. With no pin it reads nothing.
/// An absent intent is logged and the step runs, since the server already
/// confirmed [pin]; any other change throws [AccountDeletionIntentChanged].
/// [logUnchanged] also records an unchanged intent, so taking the pin shows.
Future<void> recheckAccountDeletionIntent(
  LocalDataAccountErasureIntentPersistence persistence,
  LocalDataAccountErasureIntent? pin,
  String step, {
  bool logUnchanged = false,
  Duration? readBudget,
}) async {
  if (pin == null) return;
  final state = await readAccountDeletionIntentState(
    persistence,
    pin,
    readBudget: readBudget,
  );
  if (state == null && !logUnchanged) return;
  logAccountDeletionIntentRecheck(step, state?.logToken ?? 'unchanged');
  if (state == null || state == AccountDeletionIntentState.absent) return;
  throw AccountDeletionIntentChanged(step: step, state: state);
}

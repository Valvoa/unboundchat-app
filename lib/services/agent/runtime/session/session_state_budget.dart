// SPDX-License-Identifier: MIT
import '../../../../core/errors/exceptions.dart';

/// A state write exceeded the existing session budget before it committed.
final class SessionStateBudgetException extends ArgumentError
    with LoggableError {
  SessionStateBudgetException() : super('Session state exceeds 64 KB.');
  @override
  String get errorCode => AppErrorCode.agentSessionStateTooLarge;
}

/// An optional per-turn write did not fit its reserved bookkeeping allowance.
final class SessionBookkeepingBudgetException extends ArgumentError
    with LoggableError {
  SessionBookkeepingBudgetException()
    : super('Bookkeeping exceeds its byte budget.');
  @override
  String get errorCode => AppErrorCode.agentSessionBookkeepingTooLarge;
}

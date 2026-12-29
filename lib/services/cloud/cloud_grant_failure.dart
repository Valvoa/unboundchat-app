// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/errors/exceptions.dart';

/// The client/verifier already emitted the terminal diagnostic. Session owners
/// retain unexpired authority on unknown outcomes without reporting the same
/// failure a second time.
mixin CloudGrantFailureReported {}

/// A grant operation failed after its own boundary already logged why.
final class CloudGrantOperationFailure extends StateError
    with LoggableError, CloudGrantFailureReported {
  CloudGrantOperationFailure() : super('Cloud operation unavailable');
  @override
  String get errorCode => AppErrorCode.asyncReadFailed;
}

/// A grant operation ran out of time; the bounded deadline already logged it.
final class CloudGrantOperationTimeout extends TimeoutException
    with LoggableError, CloudGrantFailureReported {
  CloudGrantOperationTimeout() : super('Cloud outcome unknown');
  @override
  String get errorCode => AppErrorCode.providerTimeout;
}

/// A received grant failed verification; the verifier already logged it.
final class CloudGrantVerificationFailure
    with LoggableError, CloudGrantFailureReported
    implements Exception {
  const CloudGrantVerificationFailure();
  @override
  String get errorCode => AppErrorCode.asyncReadFailed;
}

/// Only an authenticated authority response may confirm revocation.
final class CloudGrantRevoked extends StateError
    with LoggableError, CloudGrantFailureReported {
  CloudGrantRevoked() : super('Cloud authority revoked');
  @override
  String get errorCode => AppErrorCode.cloudGrantRevoked;
}

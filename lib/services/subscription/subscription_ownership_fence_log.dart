// SPDX-License-Identifier: MIT
import '../logging/app_logger.dart';
import '../logging/log_event.dart';
import '../logging/log_fields.dart';

/// Records that subscription work was refused because the local data
/// partition and the signed-in account do not both belong to its user.
///
/// The refusal is the same in both cases; only the diagnosis differs. With
/// [signingIn] the account is already signed in while the partition is still
/// Guest: the work raced the partition switch of a sign-in and was fenced as
/// designed, so it logs [transition] with `reason=identity_transition` and no
/// error code. Anything else is a real ownership mismatch and logs [blocked]
/// with `reason=ownership_mismatch`, plus [mismatchCode] where the site has
/// one.
void logSubscriptionOwnershipFence({
  required bool signingIn,
  required LogEvent blocked,
  required LogEvent transition,
  String? phase,
  String? mismatchCode,
  Map<String, LogValue> fields = const {},
}) {
  AppLogger.instance.event(
    signingIn ? transition : blocked,
    fields: {
      if (phase != null) 'phase': LogValue.token(phase),
      'reason': LogValue.token(
        signingIn ? 'identity_transition' : 'ownership_mismatch',
      ),
      if (!signingIn && mismatchCode != null)
        'errorCode': LogValue.errorCode(mismatchCode),
      ...fields,
    },
  );
}

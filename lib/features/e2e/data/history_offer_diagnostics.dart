// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/errors/exceptions.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import 'history_import_provider.dart';

/// Capability failures collapse the contextual shortcut, never the Settings
/// destination. The owner records each distinct omission transition.
void recordHistoryOfferOmitted(WidgetRef ref, String reason, {Object? error}) {
  ref.read(hermesHistoryImportDiagnosticsProvider)(
    error == null
        ? LogEvents.apiHistoryImportOk
        : LogEvents.apiHistoryImportFailed,
    fields: {
      'operation': LogValue.token('offer'),
      'outcome': LogValue.token('not_shown'),
      'reason': LogValue.token(reason),
      if (error != null) ...{
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
      },
    },
  );
}

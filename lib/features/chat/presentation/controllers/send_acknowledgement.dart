// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../services/logging/log_events.dart';

/// Waits for a send's real settlement, including after its UI budget expires.
///
/// The budget only records slow admission. It cannot reject a write that is
/// still running, release the duplicate-send lock, or discard its late result.
/// Callers retain their pending UI and handle real errors at settlement.
Future<T> waitForSendAcknowledgement<T>(
  Future<T> settlement, {
  Duration within = InteractionBudgets.provider,
}) async {
  try {
    return await bounded<T>(
      settlement,
      within: within,
      onTimeout: LogEvents.uiActionTimedOut,
    );
    // log-hygiene: ignore bounded reports the deadline; settlement owns feedback.
  } on TimeoutException {
    return settlement;
  }
}

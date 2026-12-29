// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import 'free_tier_providers.dart';

/// Shared quota refresh for settled free-tier turns on either chat runtime.
final freeTierStatusRefreshProvider = Provider<void Function()>((ref) {
  return () {
    if (!ref.mounted) return;
    ref.invalidate(freeTierStatusProvider);
    AppLogger.instance.event(LogEvents.chatFreeTierRefreshObserved);
  };
});

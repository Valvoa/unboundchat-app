// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/ai_safety_policy.dart';

/// Whether this build discloses the store safety instruction in settings.
///
/// Only the disclosure reads this provider, so tests can show both builds. The
/// request code keeps reading [includeAiSafetyPolicy] directly, which keeps the
/// instruction itself independent of any override.
final includeAiSafetyPolicyProvider = Provider<bool>(
  (_) => includeAiSafetyPolicy,
);

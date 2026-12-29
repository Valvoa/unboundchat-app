// SPDX-License-Identifier: MIT
// Test transport budgets only; production capability deadlines are unchanged.
import 'dart:io';

class ResearchNativeTrialLimits {
  ResearchNativeTrialLimits.fromEnvironment([Map<String, String>? environment])
    : perCallSeconds = _bounded(
        environment ?? Platform.environment,
        'UNBOUND_RESEARCH_PER_CALL_SECONDS',
        90,
        90,
        300,
      ),
      totalSeconds = _bounded(
        environment ?? Platform.environment,
        'UNBOUND_RESEARCH_TOTAL_SECONDS',
        300,
        300,
        900,
      );

  final int perCallSeconds;
  final int totalSeconds;
  Duration get perCall => Duration(seconds: perCallSeconds);
  Duration get total => Duration(seconds: totalSeconds);
  Duration get testTimeout => Duration(seconds: totalSeconds + 60);

  static int _bounded(
    Map<String, String> environment,
    String key,
    int fallback,
    int minimum,
    int maximum,
  ) {
    final raw = environment[key];
    if (raw == null) return fallback;
    final value = int.tryParse(raw);
    if (value == null || value < minimum || value > maximum) {
      throw ArgumentError('$key must be an integer in $minimum..$maximum');
    }
    return value;
  }
}

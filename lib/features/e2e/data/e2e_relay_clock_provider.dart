// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/local_data/local_data_identity.dart';

/// Partition-local TLS relay samples. A different origin cannot set the boot
/// proof clock, and elapsed time never depends on subsequent wall-clock jumps.
final e2eRelayClockProvider = Provider<E2eRelayClock>((ref) {
  ref.watch(localDataIdentityProvider);
  return E2eRelayClock();
});

final class E2eRelayClock {
  final _samples = <String, ({int relayNow, Stopwatch elapsed})>{};

  String _origin(String url) => Uri.parse(url).replace(scheme: 'https').origin;

  /// Only an authenticated mailbox's relay-derived now may seed this clock.
  void record(String url, int relayNow) {
    _samples[_origin(url)] = (
      relayNow: relayNow,
      elapsed: Stopwatch()..start(),
    );
  }

  int? now(String url) {
    final sample = _samples[_origin(url)];
    return sample == null
        ? null
        : sample.relayNow + sample.elapsed.elapsedMilliseconds;
  }
}

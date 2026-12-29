// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

import 'local_data_identity.dart';
import 'local_data_partition_controller.dart';

/// Reads live providers only for work owned by the captured local identity.
final class IdentityPinnedReader {
  const IdentityPinnedReader(this._ref, this.identity);
  final Ref _ref;
  final LocalDataIdentity identity;

  /// Safe after disposal; no retired Ref is read while checking ownership.
  bool get isCurrent =>
      _ref.mounted && _ref.read(localDataIdentityProvider) == identity;

  void _requireOwner() {
    if (_ref.read(localDataIdentityProvider) != identity) {
      throw const LocalDataWorkAdmissionException();
    }
  }

  /// Refuses every deferred read after the owning account changes.
  T read<T>(ProviderListenable<T> provider) {
    _requireOwner();
    return _ref.read(provider);
  }

  /// Waits for [provider]'s next value and rechecks ownership afterwards.
  ///
  /// The subscription keeps the provider rebuilding while this call waits. A
  /// bare `read(provider.future)` taken during loading never completes if a
  /// dependency changes again while nothing listens. The second ownership
  /// check refuses a value that arrived after an account switch.
  Future<T> readFuture<T>(FutureProvider<T> provider) async {
    _requireOwner();
    final subscription = _ref.listen(provider, (_, _) {});
    try {
      final value = await _ref.read(provider.future);
      _requireOwner();
      return value;
    } finally {
      subscription.close();
    }
  }
}

/// Each reader survives graph value churn but stays pinned to one account.
final identityPinnedReaderProvider =
    Provider.family<IdentityPinnedReader, LocalDataIdentity>(
      (ref, identity) => IdentityPinnedReader(ref, identity),
    );

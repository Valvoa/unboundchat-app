// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/subscription/subscription_providers.dart';
import '../../data/tip_jar_repository.dart';
import '../../data/tip_product.dart';

final tipJarRepositoryProvider = Provider<TipJarRepository>((ref) {
  final revenueCat = ref.watch(revenueCatServiceProvider);
  return TipJarRepository(revenueCat);
});

/// Loads the localized list of tip products from the App Store.
final tipProductsProvider = FutureProvider.autoDispose<List<TipProduct>>((
  ref,
) async {
  try {
    final repo = ref.watch(tipJarRepositoryProvider);
    return await repo.loadProducts();
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.subscriptionTipProductsLoadFailed,
      error: error,
      stackTrace: stackTrace,
    );
    rethrow;
  }
});

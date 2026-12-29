// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/local_data/local_data_identity.dart';
import '../../domain/hermes_message_projection_cache.dart';
import '../helpers/hermes_body_presentation_cache.dart';

/// Route changes reuse pure projections; partition changes drop retained text.
final hermesMessageProjectionCacheProvider =
    Provider<HermesMessageProjectionCache>((ref) {
      ref.watch(localDataIdentityProvider);
      final cache = HermesMessageProjectionCache();
      ref.onDispose(cache.clear);
      return cache;
    });

/// Classifications contain no interactive controls or caller-owned callbacks.
final hermesBodyPresentationCacheProvider =
    Provider<HermesBodyPresentationCache>((ref) {
      ref.watch(localDataIdentityProvider);
      final cache = HermesBodyPresentationCache();
      ref.onDispose(cache.clear);
      return cache;
    });

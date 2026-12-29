// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../core/local_data/identity_pinned_reader.dart';

import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../api/codex_service.dart';

/// Chooses an automatic backup from the same provider when one exists.
class FallbackModelResolver {
  const FallbackModelResolver(this.ref, {this.reader});
  final Ref ref;
  final IdentityPinnedReader? reader;

  // Keeps a subscription open while waiting, so a reload cannot strand it.
  Future<T> _readFuture<T>(FutureProvider<T> provider) =>
      reader == null ? ref.read(provider.future) : reader!.readFuture(provider);

  Future<UnifiedModel?> fallbackFor(UnifiedModel model) async {
    if (model.provider == ApiProviderType.openRouter &&
        model.id != 'openrouter/auto') {
      final catalog = reader == null
          ? ref.read(allModelsProvider)
          : reader!.read(allModelsProvider);
      final candidate = catalog
          .where(
            (entry) =>
                entry.provider == ApiProviderType.openRouter &&
                entry.id == 'openrouter/auto',
          )
          .firstOrNull;
      // Never manufacture capabilities by copying a different model. A tool
      // turn needs a confirmed tool-capable backup, including vision if used.
      if (model.supportsTools) {
        if (candidate == null ||
            !candidate.supportsTools ||
            (model.supportsVision && !candidate.supportsVision)) {
          return null;
        }
        return candidate;
      }
      return candidate;
    }
    if (model.provider == ApiProviderType.chatGpt) {
      final service = await _readFuture(asyncCodexServiceProvider);
      if (service == null) return null;
      for (final candidate in await service.getModels()) {
        if (candidate.id != model.id) {
          return UnifiedModel(
            id: candidate.id,
            name: candidate.name,
            provider: ApiProviderType.chatGpt,
            contextLength: candidate.contextLength,
            supportsVision: candidate.supportsVision,
            supportsReasoning: candidate.supportsReasoning,
            supportsTools: true,
          );
        }
      }
    }
    return null;
  }
}

// SPDX-License-Identifier: MIT
import '../../features/models/data/repositories/model_repository.dart';

/// The OpenRouter catalog id of a model its vendor also serves directly.
///
/// OpenRouter namespaces vendor models (`google/gemini-3.8-flash`,
/// `openai/gpt-4o`); the direct APIs use the bare id, and Google's model list
/// may still carry its `models/` resource prefix. Returns null for providers
/// OpenRouter does not mirror under a vendor namespace.
String? openRouterCatalogId(ApiProviderType provider, String modelId) {
  var bare = modelId.trim();
  if (bare.startsWith('models/')) bare = bare.substring('models/'.length);
  if (bare.isEmpty) return null;
  return switch (provider) {
    ApiProviderType.google => 'google/${bare.toLowerCase()}',
    ApiProviderType.openAi => 'openai/${bare.toLowerCase()}',
    ApiProviderType.chatGpt => null,
    ApiProviderType.openRouter || ApiProviderType.selfHosted => null,
  };
}

/// The OpenRouter catalog entry serving the same model as [direct], if the
/// loaded catalog has one.
UnifiedModel? findOpenRouterCatalogTwin(
  Iterable<UnifiedModel> catalog,
  UnifiedModel direct,
) {
  final id = openRouterCatalogId(direct.provider, direct.id);
  if (id == null) return null;
  for (final candidate in catalog) {
    if (candidate.provider == ApiProviderType.openRouter &&
        candidate.id == id) {
      return candidate;
    }
  }
  return null;
}

// Build suffixes naming a dated or numbered snapshot of the same model:
// Year-month-day suffixes, `-001`, `-latest`, and Gemini preview dates such
// as `-05-20`
// or `-09-2025`.
final _snapshotSuffix = RegExp(
  r'-(\d{4}-\d{2}-\d{2}|\d{3}|latest|\d{2}-\d{2}|\d{2}-\d{4})$',
);

/// OpenRouter ids that may describe [modelId], most specific first.
///
/// Starts with [openRouterCatalogId], then OpenAI's fine-tune base
/// (`ft:<base>:<org>::<id>`), then each snapshot-stripped base:
/// A dated GPT-4o id yields its dated OpenRouter id, then `openai/gpt-4o`.
/// OpenRouter ids are their own single candidate; empty for providers
/// OpenRouter does not mirror.
List<String> openRouterCatalogIdCandidates(
  ApiProviderType provider,
  String modelId,
) {
  if (provider == ApiProviderType.openRouter) return [modelId];
  final exact = openRouterCatalogId(provider, modelId);
  if (exact == null) return const [];
  final candidates = <String>[exact];
  final slash = exact.indexOf('/');
  final vendor = exact.substring(0, slash);
  var bare = exact.substring(slash + 1);
  if (provider == ApiProviderType.openAi && bare.startsWith('ft:')) {
    final parts = bare.split(':');
    if (parts.length > 1 && parts[1].isNotEmpty) {
      bare = parts[1];
      candidates.add('$vendor/$bare');
    }
  }
  while (true) {
    final next = bare.replaceFirst(_snapshotSuffix, '');
    if (next == bare || next.isEmpty) break;
    bare = next;
    candidates.add('$vendor/$bare');
  }
  return candidates;
}

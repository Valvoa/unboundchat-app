// SPDX-License-Identifier: MIT
import '../../api/streaming_chunk.dart';
import '../../../features/models/data/repositories/model_repository.dart';

/// Original request usage and generation evidence for one committed iteration.
final class UsageIteration {
  const UsageIteration({
    this.generationId,
    this.usage,
    this.provider,
    this.modelId,
  });
  final String? generationId;
  final TokenUsage? usage;

  /// Provider and model selected for this original request, before later turns.
  final ApiProviderType? provider;
  final String? modelId;
}

/// Tracks token usage and OpenRouter generation IDs across the
/// iterations of one agentic tool-call loop.
///
/// Each agentic iteration emits its own usage chunk and generation ID;
/// the final cost calculation needs the sum of prompt+completion tokens
/// across all iterations plus the full list of generation IDs (so cost
/// can be fetched per-generation and aggregated). This class owns that
/// cumulative state, leaving the orchestrator free to focus on the
/// re-stream control flow.
///
/// **Scope split**:
/// - Per-iteration state (`tokenUsage`, `generationId` on the live
///   [StreamingSession]) is owned by the session itself — it's
///   transient and gets reset between iterations.
/// - Cumulative state (this class) survives across iterations until the
///   stream completes.
/// - Cost fetching (`OpenRouter /generation` HTTP call + writes to the
///   messages table + cost-event ledger + budget tracker) intentionally
///   stays in `ChatStreamingService` itself — it reads six different
///   Riverpod providers, far more dependencies than the tracker should
///   know about.
///
/// See `docs/tool_execution.md` for the iteration model.
class UsageTracker {
  /// SHA-256 prefix of the API key used for this streaming session.
  /// Surfaced to the cost-event ledger so per-key spend can be queried
  /// without ever storing the raw key.
  final String apiKeyHash;

  bool _iterationCommitted = false;
  int? _committedIndex;
  final List<UsageIteration> _iterations = [];
  int _totalPromptTokens = 0;
  int _totalCompletionTokens = 0;
  int _totalCachedTokens = 0;
  final List<String> _generationIds = [];
  final Map<String, TokenUsage> _generationUsage = {};

  UsageTracker({required this.apiKeyHash});

  /// Original request metadata must remain per iteration: tier boundaries,
  /// cache/modalities and tariff dates cannot be priced from cumulative sums.
  List<UsageIteration> get iterations => List.unmodifiable(_iterations);
  bool get isIterationCommitted => _iterationCommitted;

  /// Sum of `promptTokens` recorded across every committed iteration.
  int get totalPromptTokens => _totalPromptTokens;

  /// Sum of `completionTokens` recorded across every committed iteration.
  int get totalCompletionTokens => _totalCompletionTokens;

  /// Sum of cache-read tokens recorded across every committed iteration.
  int get totalCachedTokens => _totalCachedTokens;

  /// Whether at least one generation ID was captured (cost fetch is
  /// guarded by this).
  bool get hasGenerationIds => _generationIds.isNotEmpty;

  /// The generation IDs from every committed iteration, in order.
  /// Returned as an unmodifiable view — callers must not mutate.
  List<String> get generationIds => List.unmodifiable(_generationIds);

  /// Provider-reported usage paired with the generation that emitted it.
  Map<String, TokenUsage> get generationUsage =>
      Map.unmodifiable(_generationUsage);

  /// Commit one iteration's usage and generation ID into the running
  /// totals. Both arguments are nullable — when a stream completes
  /// without usage or a generation ID (free tier, error, etc.) the
  /// corresponding fields are simply not advanced.
  void commitIteration({
    TokenUsage? usage,
    String? generationId,
    UnifiedModel? model,
  }) {
    _iterationCommitted = true;
    _committedIndex = _iterations.length;
    _iterations.add(
      UsageIteration(
        generationId: generationId,
        usage: usage,
        provider: model?.provider,
        modelId: model?.id,
      ),
    );
    if (usage != null) {
      _totalPromptTokens += usage.promptTokens;
      _totalCompletionTokens += usage.completionTokens;
      _totalCachedTokens += usage.cachedTokens ?? 0;
    }
    captureGenerationId(generationId);
    if (generationId != null && usage != null) {
      _generationUsage[generationId] = usage;
    }
  }

  /// Start a new iteration after the session clears its transient usage.
  void beginIteration() {
    _iterationCommitted = false;
    _committedIndex = null;
  }

  /// Capture terminal metadata and count usage only if this iteration has
  /// not already been committed by normal completion or an earlier settlement.
  void settleTerminalUsage({
    TokenUsage? usage,
    String? generationId,
    UnifiedModel? model,
  }) {
    if (!_iterationCommitted) {
      commitIteration(usage: usage, generationId: generationId, model: model);
    } else {
      captureGenerationUsage(generationId, usage);
    }
  }

  /// Capture a billed generation without advancing token totals.
  ///
  /// Error, cancellation, and deleted-message paths can call this after an
  /// iteration was already committed, so generation IDs are deduplicated.
  void captureGenerationId(String? generationId) {
    if (generationId != null && !_generationIds.contains(generationId)) {
      _generationIds.add(generationId);
    }
  }

  /// Capture terminal metadata without advancing cumulative token totals.
  void captureGenerationUsage(String? generationId, TokenUsage? usage) {
    final index = _committedIndex;
    if (index != null && _iterationCommitted) {
      final previous = _iterations[index];
      _iterations[index] = UsageIteration(
        generationId: generationId ?? previous.generationId,
        usage: usage ?? previous.usage,
        provider: previous.provider,
        modelId: previous.modelId,
      );
    }
    captureGenerationId(generationId);
    if (generationId != null && usage != null) {
      _generationUsage[generationId] = usage;
    }
  }
}

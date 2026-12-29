// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math' as math;

import '../../../../core/errors/exceptions.dart';
import '../../../../features/settings/data/providers/budget_provider.dart';
import '../../agent_run_lifecycle.dart';
import '../../../privacy/ai_transfer_client_admission.dart';

import '../../../../features/agent/domain/runtime/session_message.dart';
import '../contracts/prompt_types.dart';
import '../contracts/session_store.dart';
import '../prompt/hermes_prompt_texts_adapter.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import 'token_estimator.dart';
import '../../trace/agent_trace.dart';
import '../prompts/browser_guidance.dart';
import 'compaction_source_evidence.dart';

/// Large windows still need a latency and cost limit: hundreds of thousands
/// of input tokens can cost minutes and many times the usual price per step.
const effectiveContextTokenCeiling = 200000;

/// Limits and token budgets used by the Hermes-style compressor.
class CompressionConfig {
  const CompressionConfig({
    this.thresholdPercent = 0.50,
    this.protectFirstN = 3,
    this.protectLastN = 20,
    this.maxTailMessageFloor = 8,
    this.leanTailFloorTokens = 10000,
    this.leanTailCapTokens = 25000,
    this.tailMaxContextFraction = 0.20,
    this.summaryRatio = 0.20,
    this.minSummaryTokens = 2000,
    this.summaryTokensCeiling = 10000,
    this.minimumContextLength = 64000,
    this.minContextTriggerRatio = 0.85,
    this.charsPerToken = 4,
  });
  final double thresholdPercent;
  final int protectFirstN;
  final int protectLastN;
  final int maxTailMessageFloor;
  final int leanTailFloorTokens;
  final int leanTailCapTokens;
  final double tailMaxContextFraction;
  final double summaryRatio;
  final int minSummaryTokens;
  final int summaryTokensCeiling;
  final int minimumContextLength;
  final double minContextTriggerRatio;
  final int charsPerToken;
}

/// Why a compression attempt left the session unchanged.
enum CompressionSkipReason {
  belowThreshold('below_threshold'),
  insufficientMessages('insufficient_messages'),
  noCompressibleWindow('no_compressible_window'),
  blockedIneffective('blocked_ineffective'),
  summaryAbortedAuthOrQuota('summary_aborted_auth_or_quota');

  const CompressionSkipReason(this.logToken);

  /// Stable diagnostic token; the enum name may be renamed freely.
  final String logToken;
}

/// Reports a forced compaction (the retry after a provider context error)
/// that left the session unchanged, so an exported log tells a free-tier
/// skip, a short session and an uncompressible tail apart.
void logForcedCompactionSkipped({
  required String reason,
  required bool freeTier,
  required int activeCount,
}) {
  AppLogger.instance.event(
    LogEvents.agentContextCompactionDegraded,
    fields: {
      'phase': LogValue.token('forced_skipped'),
      'reason': LogValue.token(reason),
      'freeTier': LogValue.flag(freeTier),
      'activeCount': LogValue.count(activeCount),
    },
  );
}

/// The rows changed by compression, or its reason for skipping.
class CompressionResult {
  const CompressionResult({
    required this.applied,
    this.skipped,
    this.deactivatedIds = const [],
    this.activeAfter = const [],
    this.usedFallbackSummary = false,
  });
  final bool applied;
  final CompressionSkipReason? skipped;
  final List<int> deactivatedIds;
  final List<SessionMessage> activeAfter;
  final bool usedFallbackSummary;
}

/// Produces a compact summary of the older part of a session.
typedef CompressionSummarizer =
    Future<String?> Function({
      required String instructions,
      required String transcript,
      required int maxOutputTokens,
    });

/// The caller uses this for provider auth and quota errors; those must not alter history.
class CompressionAuthOrQuotaException implements Exception {
  const CompressionAuthOrQuotaException();
}

/// Shrinks old session history when the model context nears its limit.
class ContextCompressor {
  ContextCompressor({
    CompressionConfig config = const CompressionConfig(),
    required HermesPromptTexts texts,
  }) : _config = config,
       _texts = texts,
       _estimator = TokenEstimator(charsPerToken: config.charsPerToken);
  final CompressionConfig _config;
  final HermesPromptTexts _texts;
  final TokenEstimator _estimator;

  int thresholdTokens({required int contextLength, int? maxOutputTokens}) {
    final usable = contextLength - (maxOutputTokens ?? 0);
    final window = usable > 0 ? usable : contextLength;
    final percent = contextLength < 512000
        ? math.max(_config.thresholdPercent, 0.75)
        : _config.thresholdPercent;
    final byPercent = (window * percent).floor();
    var threshold = math.max(byPercent, _config.minimumContextLength);
    final cap = (window * _config.minContextTriggerRatio).floor();
    if (threshold > byPercent && threshold > cap) {
      threshold = math.max(byPercent, cap);
    }
    if (threshold >= window) return math.max(1, math.min(cap, window - 1));
    return math.min(threshold, effectiveContextTokenCeiling);
  }

  int promptTokens({
    required AgentSessionRecord session,
    required List<SessionMessage> active,
    String? modelKey,
    int fixedTokens = 0,
  }) {
    final anchor = session.lastPromptTokens;
    final lastSeq = session.state['lastModelSeq'];
    if (anchor == null ||
        (modelKey != null && session.state['lastModelKey'] != modelKey)) {
      return fixedTokens + _estimator.messages(active);
    }
    if (lastSeq is int) {
      return math.max(
        fixedTokens + _estimator.messages(active),
        _estimator.anchored(
          providerTokens: anchor,
          active: active,
          lastModelSeq: lastSeq,
        ),
      );
    }
    // Wall clocks do not prove which rows a provider counted (same-second SQL
    // timestamps and reconstruction can alias). Legacy anchors are estimates.
    return fixedTokens + _estimator.messages(active);
  }

  bool shouldCompress({
    required int promptTokens,
    required int contextLength,
    int? maxOutputTokens,
    required AgentSessionRecord session,
  }) {
    final threshold = thresholdTokens(
      contextLength: contextLength,
      maxOutputTokens: maxOutputTokens,
    );
    if (promptTokens < threshold) return false;
    return (session.state['compressionIneffectiveStreak'] as int? ?? 0) < 2 &&
        (session.state['compressionFallbackStreak'] as int? ?? 0) < 2;
  }

  int _tailStart(List<SessionMessage> active, int headEnd, int contextLength) {
    final raw = math.max(
      _config.leanTailFloorTokens,
      math.min(_config.leanTailCapTokens, (contextLength * 0.025).floor()),
    );
    final budget = math.min(
      raw,
      (contextLength * _config.tailMaxContextFraction).floor(),
    );
    final floor = math.max(
      3,
      math.min(_config.protectLastN, _config.maxTailMessageFloor),
    );
    var spent = 0;
    var cut = active.length;
    for (var i = active.length - 1; i >= headEnd; i--) {
      final cost = _estimator.message(active[i]);
      if (spent + cost > (budget * 1.5).floor() &&
          active.length - cut >= floor) {
        break;
      }
      spent += cost;
      cut = i;
      if (spent >= budget && active.length - cut >= floor) break;
    }
    if (cut <= headEnd) {
      cut = math.max(headEnd + 2, active.length - floor);
    }
    final lastAssistant = active.lastIndexWhere(
      (row) => row.role == SessionRole.assistant,
    );
    if (lastAssistant >= headEnd) cut = math.min(cut, lastAssistant);
    // A tool call and its results are an indivisible group.
    while (cut > headEnd &&
        cut < active.length &&
        active[cut].role == SessionRole.tool) {
      cut--;
    }
    return cut;
  }

  SessionMessageDraft _copy(
    SessionMessage row, {
    List<SessionContentPart>? content,
  }) => SessionMessageDraft(
    role: row.role,
    kind: row.kind,
    content: content ?? row.content,
    toolCalls: row.toolCalls,
    toolCallId: row.toolCallId,
    toolName: row.toolName,
    reasoningText: row.reasoningText,
    providerReplay: row.providerReplay,
    copyOfId: row.id,
    turnRunId: row.turnRunId,
    chatMessageId: row.chatMessageId,
    effect: row.effect,
    display: row.display,
  );

  List<SessionContentPart> _historicalContent(
    SessionMessage row,
    int index,
    int tailStart,
    int latestImageUser,
    Map<String, SessionToolCall> calls,
  ) {
    final parts = <SessionContentPart>[];
    for (final part in row.content) {
      if (part is SessionImagePart &&
          latestImageUser >= 0 &&
          index < latestImageUser) {
        parts.add(const SessionTextPart('[image omitted after compaction]'));
      } else if (part is SessionTextPart &&
          row.role == SessionRole.tool &&
          index < tailStart &&
          part.text.length >= 200) {
        final call = calls[row.toolCallId];
        final name = row.toolName ?? call?.name ?? 'tool';
        final stub = _texts is HermesPromptTextsAdapter
            ? _texts.summarizeToolResult(
                name,
                call?.argumentsJson,
                part.text,
                outcome: row.display.outcome,
                effect: row.effect,
              )
            : '[$name] ${part.text.length} chars result';
        parts.add(SessionTextPart(stub));
      } else {
        parts.add(part);
      }
    }
    return parts;
  }

  String _fallback(List<SessionMessage> middle) {
    final asks = middle
        .where((row) => row.role == SessionRole.user)
        .map((row) => row.text.trim())
        .where((text) => text.isNotEmpty)
        .take(6)
        .toList();
    final tools =
        middle
            .expand((row) => row.toolCalls.map((call) => call.name))
            .toSet()
            .toList()
          ..sort();
    final files = <String>{};
    final pathPattern = RegExp(r'"(?:path|file_path)"\s*:\s*"([^"]+)"');
    for (final row in middle) {
      for (final call in row.toolCalls) {
        if (call.name != 'write_file' && call.name != 'patch') continue;
        final path = pathPattern.firstMatch(call.argumentsJson)?.group(1);
        if (path != null) files.add(path);
      }
    }
    final errors =
        middle
            .where((row) => row.display.outcome == SessionToolOutcome.error)
            .map((row) => row.toolName)
            .whereType<String>()
            .toSet()
            .toList()
          ..sort();
    return [
      if (asks.isNotEmpty) 'User asks: ${asks.join('; ')}',
      if (tools.isNotEmpty) 'Tools used: ${tools.join(', ')}',
      if (files.isNotEmpty)
        'File paths requested: ${(files.toList()..sort()).join(', ')}',
      if (errors.isNotEmpty) 'Errors: ${errors.join(', ')}',
      for (final row in middle.where((row) => row.role == SessionRole.tool))
        '[${row.toolName ?? 'tool'}] '
            'outcome=${(row.display.outcome ?? SessionToolOutcome.unknown).name} '
            'effect=${row.effect.name}',
    ].join('\n');
  }

  /// Compacts through the same overridable policy and traces the saved result.
  Future<CompressionResult> compressTraced({
    required AgentRunTrace trace,
    required SessionStore store,
    required AgentSessionRecord session,
    required List<SessionMessage> active,
    required CompressionSummarizer summarizer,
    required int contextLength,
    bool force = false,
    String? focusTopic,
    String? modelKey,
    int fixedTokens = 0,
    int? maxOutputTokens,
    void Function()? requireCurrent,
  }) async {
    final current = promptTokens(
      session: session,
      active: active,
      modelKey: modelKey,
      fixedTokens: fixedTokens,
    );
    final result = await compress(
      store: store,
      session: session,
      active: active,
      summarizer: summarizer,
      contextLength: contextLength,
      force: force,
      focusTopic: focusTopic,
      modelKey: modelKey,
      fixedTokens: fixedTokens,
      maxOutputTokens: maxOutputTokens,
      requireCurrent: requireCurrent,
    );
    if (result.applied) {
      final after = result.activeAfter;
      trace.record(
        AgentTraceKind.compaction,
        status: AgentTraceStatus.ok,
        data: {
          'beforeChars': active.fold<int>(
            0,
            (sum, row) => sum + row.text.length,
          ),
          'afterChars': after.fold<int>(0, (sum, row) => sum + row.text.length),
          'reason': force
              ? 'forced'
              : current >= effectiveContextTokenCeiling
              ? 'effective_context_ceiling'
              : 'context_window',
        },
      );
    } else if (force) {
      // The turn stops with a context error next; say why nothing shrank.
      // A free-tier budget refusal never gets here: the loop skips the
      // forced compaction and reports that skip itself.
      logForcedCompactionSkipped(
        reason: result.skipped?.logToken ?? 'not_applied',
        freeTier: false,
        activeCount: active.length,
      );
    }
    return result;
  }

  Future<CompressionResult> compress({
    required SessionStore store,
    required AgentSessionRecord session,
    required List<SessionMessage> active,
    required CompressionSummarizer summarizer,
    required int contextLength,
    bool force = false,
    String? focusTopic,
    String? modelKey,
    int fixedTokens = 0,
    int? maxOutputTokens,
    void Function()? requireCurrent,
  }) async {
    requireCurrent?.call();
    final threshold = thresholdTokens(
      contextLength: contextLength,
      maxOutputTokens: maxOutputTokens,
    );
    final current = promptTokens(
      session: session,
      active: active,
      modelKey: modelKey,
      fixedTokens: fixedTokens,
    );
    if (!force && current < threshold) {
      await store.patchSession(
        session.id,
        const AgentSessionStatePatch(
          stateUpdates: {
            'compressionIneffectiveStreak': 0,
            'compressionFallbackStreak': 0,
          },
        ),
      );
      return const CompressionResult(
        applied: false,
        skipped: CompressionSkipReason.belowThreshold,
      );
    }
    if (!force &&
        !shouldCompress(
          promptTokens: current,
          contextLength: contextLength,
          maxOutputTokens: maxOutputTokens,
          session: session,
        )) {
      return const CompressionResult(
        applied: false,
        skipped: CompressionSkipReason.blockedIneffective,
      );
    }
    var headEnd = session.compressionCount == 0
        ? math.min(_config.protectFirstN, active.length)
        : 0;
    while (headEnd < active.length &&
        headEnd > 0 &&
        active[headEnd].role == SessionRole.tool) {
      headEnd++;
    }
    if (active.length <= headEnd + 4) {
      return const CompressionResult(
        applied: false,
        skipped: CompressionSkipReason.insufficientMessages,
      );
    }
    final tailStart = _tailStart(active, headEnd, contextLength);
    if (tailStart <= headEnd) {
      return const CompressionResult(
        applied: false,
        skipped: CompressionSkipReason.noCompressibleWindow,
      );
    }
    // The request survives independently of the tail: pinning the boundary to
    // it would make a single long autonomous turn permanently uncompactable.
    final requestIndex = active.lastIndexWhere(
      (row) =>
          row.role == SessionRole.user &&
          row.kind != SessionMessageKind.compactionSummary,
    );
    final preserveRequest = requestIndex >= headEnd && requestIndex < tailStart;
    final middle = [
      for (var i = headEnd; i < tailStart; i++)
        if (!preserveRequest || i != requestIndex) active[i],
    ];
    if (middle.isEmpty) {
      return const CompressionResult(
        applied: false,
        skipped: CompressionSkipReason.noCompressibleWindow,
      );
    }
    final previous = active
        .where(
          (row) =>
              row.kind == SessionMessageKind.compactionSummary ||
              row.text.contains(_texts.mergedSummaryDelimiter),
        )
        .map((row) => row.text)
        .lastOrNull;
    final summarizerCalls = <String, SessionToolCall>{
      for (final row in active)
        for (final call in row.toolCalls) call.id: call,
    };
    final ordinaryTranscript = middle
        .map((row) {
          final call = summarizerCalls[row.toolCallId];
          final text =
              row.role == SessionRole.tool &&
                  row.text.length >= 200 &&
                  _texts is HermesPromptTextsAdapter
              ? _texts.summarizeToolResult(
                  row.toolName ?? call?.name ?? 'tool',
                  call?.argumentsJson,
                  row.text,
                  outcome: row.display.outcome,
                  effect: row.effect,
                )
              : row.text;
          final calls = row.toolCalls.isEmpty
              ? ''
              : '\n${row.toolCalls.map((call) => '${call.name}(${call.argumentsJson})').join('\n')}';
          return '${row.role.name}: $text$calls';
        })
        .join('\n\n');
    var browserEvidence = browserCompactionEvidence(
      rows: active.take(tailStart),
      calls: summarizerCalls,
      previous: session.state['compactionBrowserEvidence'],
    );
    final browserReference = renderBrowserCompactionEvidence(browserEvidence);
    final evidence = prepareCompactionSourceEvidence(
      historical: active.take(tailStart).toList(),
      calls: summarizerCalls,
      ordinaryTranscript: ordinaryTranscript,
      maxChars: math.max(
        0,
        _config.summaryTokensCeiling * _config.charsPerToken -
            browserReference.length -
            1,
      ),
      previousEvidence: session.state['compactionEvidence'],
    );
    final middleTokens = _estimator.messages(middle);
    final budget = (middleTokens * _config.summaryRatio)
        .round()
        .clamp(
          _config.minSummaryTokens,
          math.min(
            _config.summaryTokensCeiling,
            math.max(_config.minSummaryTokens, (contextLength * 0.05).floor()),
          ),
        )
        .toInt();
    String? summary;
    var fallback = false;
    try {
      summary = await summarizer(
        instructions: [
          _texts.compactionInstructions(
            previousSummary: previous,
            focusTopic: focusTopic,
          ),
          if (browserEvidence.isNotEmpty) browserCompactionInstructions,
        ].join('\n'),
        transcript: '${evidence.transcript}\n$browserReference',
        maxOutputTokens: budget,
      );
      requireCurrent?.call();
    } on BudgetExceededException {
      // Paid admission refusal belongs to the caller; no replacement transcript
      // may be committed when summarization was never authorized.
      rethrow;
    } on AgentRunCancelledException {
      rethrow;
    } on AiTransferAdmissionException {
      rethrow;
    } on CompressionAuthOrQuotaException {
      AppLogger.instance.event(
        LogEvents.agentContextCompactionDegraded,
        fields: {'phase': LogValue.token('auth_or_quota_abort')},
      );
      return const CompressionResult(
        applied: false,
        skipped: CompressionSkipReason.summaryAbortedAuthOrQuota,
      );
    } catch (error) {
      requireCurrent?.call();
      if (error is LoggableError &&
          {
            AppErrorCode.providerAuthenticationFailed,
            AppErrorCode.providerPaymentRequired,
            AppErrorCode.providerFreeTierExhausted,
          }.contains(error.errorCode)) {
        AppLogger.instance.event(
          LogEvents.agentContextCompactionDegraded,
          fields: {'phase': LogValue.token('auth_or_quota_abort')},
        );
        return const CompressionResult(
          applied: false,
          skipped: CompressionSkipReason.summaryAbortedAuthOrQuota,
        );
      }
      AppLogger.instance.event(
        LogEvents.agentContextCompactionDegraded,
        fields: {'phase': LogValue.token('summary_fallback')},
      );
      summary = null;
    }
    requireCurrent?.call();
    if (summary == null || summary.trim().isEmpty) {
      fallback = true;
      summary = _fallback(middle);
    }
    if (evidence.provenance.isNotEmpty) {
      summary = '$summary\n\n${evidence.provenance}';
    }
    final latestState = (await store.getSession(session.id))!.state;
    requireCurrent?.call();
    final stateWithoutEvidence = {...latestState}
      ..remove('compactionEvidence')
      ..remove('compactionBrowserEvidence')
      ..addAll({
        'compressionIneffectiveStreak':
            (session.state['compressionIneffectiveStreak'] as int? ?? 0) + 1,
        'compressionFallbackStreak':
            (session.state['compressionFallbackStreak'] as int? ?? 0) + 1,
      });
    final remainingStateBytes =
        agentSessionStateMaxBytes -
        utf8.encode(jsonEncode(stateWithoutEvidence)).length;
    if (browserEvidence.isNotEmpty) {
      final browserKeyBytes = utf8
          .encode(',"compactionBrowserEvidence":')
          .length;
      final browserBudget = remainingStateBytes - browserKeyBytes;
      // Reserve headroom for later control state when possible. If it is
      // already occupied, a tiny uncertainty marker still permits compaction.
      browserEvidence =
          boundBrowserCompactionEvidence(
            browserEvidence,
            math.max(0, browserBudget - 24 * 1024),
          ) ??
          boundBrowserCompactionEvidence(
            browserEvidence,
            browserBudget,
            omitDetails: true,
          ) ??
          const {};
      if (browserEvidence.isEmpty) {
        return const CompressionResult(
          applied: false,
          skipped: CompressionSkipReason.noCompressibleWindow,
        );
      }
      stateWithoutEvidence['compactionBrowserEvidence'] = browserEvidence;
      summary =
          '$summary\n\n${renderBrowserCompactionEvidence(browserEvidence)}';
    }
    final availableStateBytes =
        agentSessionStateMaxBytes -
        24 * 1024 -
        utf8.encode(jsonEncode(stateWithoutEvidence)).length -
        utf8.encode(',"compactionEvidence":').length;
    final ledger = evidence.ledger.isEmpty
        ? null
        : boundCompactionEvidenceLedger(
            evidence.ledger,
            math.max(0, availableStateBytes),
          );
    if (evidence.provenance.isNotEmpty &&
        (ledger == null ||
            (ledger['sources'] as List? ?? const []).length <
                (evidence.ledger['sources'] as List? ?? const []).length)) {
      summary =
          '$summary\nSource snapshot pointers did not fit session state; '
          'reread required. Raw history remains unchanged.';
    }
    final head = [
      ...active.take(headEnd),
      if (preserveRequest) active[requestIndex],
    ];
    final tail = active.skip(tailStart).toList();
    final latestImageUser = active.lastIndexWhere(
      (row) =>
          row.role == SessionRole.user &&
          row.content.any((part) => part is SessionImagePart),
    );
    final summaryText =
        '${_texts.summaryPrefix}\n\n$summary\n\n${_texts.summaryEndMarker}'
        '${session.todos.isEmpty ? '' : '\n\nPlanning state: ${jsonEncode(session.todos.map((todo) => todo.toJson()).toList())}'}';
    final lastHeadRole = head
        .where(
          (row) =>
              row.role == SessionRole.user || row.role == SessionRole.assistant,
        )
        .lastOrNull
        ?.role;
    final firstTailRole = tail
        .where(
          (row) =>
              row.role == SessionRole.user || row.role == SessionRole.assistant,
        )
        .firstOrNull
        ?.role;
    var summaryRole = lastHeadRole == SessionRole.user
        ? SessionRole.assistant
        : SessionRole.user;
    if (head.isEmpty) summaryRole = SessionRole.user;
    final replacement = <SessionMessageDraft>[
      for (var i = 0; i < head.length; i++)
        _copy(
          head[i],
          content: _historicalContent(
            head[i],
            i < headEnd ? i : requestIndex,
            tailStart,
            latestImageUser,
            summarizerCalls,
          ),
        ),
    ];
    var tailOriginalOffset = 0;
    if (firstTailRole == summaryRole && tail.isNotEmpty) {
      final first = tail.first;
      replacement.add(
        _copy(
          first,
          content: [
            SessionTextPart(
              '${_texts.mergedPriorContextHeader}\n$summaryText\n${_texts.mergedSummaryDelimiter}',
            ),
            ..._historicalContent(
              first,
              tailStart,
              tailStart,
              latestImageUser,
              summarizerCalls,
            ),
          ],
        ),
      );
      tail.removeAt(0);
      tailOriginalOffset = 1;
    } else {
      replacement.add(
        SessionMessageDraft(
          role: summaryRole,
          kind: SessionMessageKind.compactionSummary,
          content: [SessionTextPart(summaryText)],
        ),
      );
    }
    for (var i = 0; i < tail.length; i++) {
      final row = tail[i];
      replacement.add(
        _copy(
          row,
          content: _historicalContent(
            row,
            tailStart + tailOriginalOffset + i,
            tailStart,
            latestImageUser,
            summarizerCalls,
          ),
        ),
      );
    }
    final after = await store.compact(
      session.id,
      deactivateIds: active.map((row) => row.id).toList(),
      replacement: replacement,
      requireCurrent: requireCurrent,
      statePatch: (inserted) => AgentSessionStatePatch(
        stateUpdates: {
          'compressionIneffectiveStreak':
              _estimator.messages(inserted) >= threshold
              ? (session.state['compressionIneffectiveStreak'] as int? ?? 0) + 1
              : 0,
          'compactionEvidence': ?ledger,
          if (browserEvidence.isNotEmpty)
            'compactionBrowserEvidence': browserEvidence,
          'compressionFallbackStreak': fallback
              ? (session.state['compressionFallbackStreak'] as int? ?? 0) + 1
              : 0,
        },
        stateRemovals: {
          if (ledger == null) 'compactionEvidence',
          if (browserEvidence.isEmpty) 'compactionBrowserEvidence',
        },
      ),
    );
    return CompressionResult(
      applied: true,
      deactivatedIds: active.map((row) => row.id).toList(),
      activeAfter: after,
      usedFallbackSummary: fallback,
    );
  }
}

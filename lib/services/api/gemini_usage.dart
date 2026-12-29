// SPDX-License-Identifier: MIT
part of 'gemini_service.dart';

/// Accumulates authoritative usage separately from visible answer assembly.
/// Missing audio breakdown never means text pricing for an audio request.
final class _GeminiUsageAccumulator {
  _GeminiUsageAccumulator({
    required this.requestStartedAt,
    required this.hasAudioInput,
  });

  final DateTime requestStartedAt;
  final bool hasAudioInput;
  int? _prompt;
  int? _completion;
  int? _thinking;
  int _cached = 0;
  int? _audio;
  int? _cachedAudio;
  bool _additional = false;
  bool _nonTextOutput = false;
  bool _invalidModalities = false;
  String? _tier;
  int? _reportedTotal;

  /// Grounding can arrive before or after the provider's usage envelope.
  void observeAdditionalCharges(bool present) {
    _additional = _additional || present;
  }

  int? _count(Map<String, dynamic> data, String name) {
    final value = data[name];
    if (value == null) return null;
    if (value is! num ||
        !value.isFinite ||
        value < 0 ||
        value > 0x1fffffffffffff ||
        value != value.toInt()) {
      throw GeminiException('Invalid provider usage', code: 'api_error');
    }
    return value.toInt();
  }

  int? _audioCount(Object? value, int total) {
    if (value is! List) return null;
    var sum = 0;
    var audio = 0;
    for (final entry in value) {
      if (entry is! Map<String, dynamic>) return null;
      final count = _count(entry, 'tokenCount');
      final modality = entry['modality'];
      if (count == null ||
          !const {
            'TEXT',
            'IMAGE',
            'VIDEO',
            'AUDIO',
            'DOCUMENT',
          }.contains(modality)) {
        return null;
      }
      sum += count;
      if (modality == 'AUDIO') audio += count;
    }
    return sum == total ? audio : null;
  }

  TokenUsage? accept(Map<String, dynamic> data) {
    final prompt = _count(data, 'promptTokenCount');
    final completion = _count(data, 'candidatesTokenCount');
    final thinking = _count(data, 'thoughtsTokenCount');
    final cached = _count(data, 'cachedContentTokenCount');
    if (prompt != null) {
      if (_prompt != prompt) _audio = null;
      _prompt = prompt;
    }
    if (completion != null) _completion = completion;
    if (thinking != null) _thinking = thinking;
    if (cached != null) {
      if (_cached != cached) _cachedAudio = null;
      _cached = cached;
    }
    if (_prompt == null && _completion == null && _thinking == null) {
      return null;
    }
    final input = _prompt ?? 0;
    final output = (_completion ?? 0) + (_thinking ?? 0);
    if (data.containsKey('promptTokensDetails')) {
      _audio = _audioCount(data['promptTokensDetails'], input);
      _invalidModalities = _invalidModalities || _audio == null;
    }
    if (data.containsKey('cacheTokensDetails')) {
      _cachedAudio = _audioCount(data['cacheTokensDetails'], _cached);
      _invalidModalities = _invalidModalities || _cachedAudio == null;
    }
    _additional =
        _additional || (_count(data, 'toolUsePromptTokenCount') ?? 0) > 0;
    final outputDetails = data['candidatesTokensDetails'];
    if (outputDetails is List) {
      _invalidModalities =
          _invalidModalities ||
          _completion == null ||
          _audioCount(outputDetails, _completion!) == null;
      _nonTextOutput =
          _nonTextOutput ||
          outputDetails.any(
            (entry) => entry is! Map || entry['modality'] != 'TEXT',
          );
    } else if (outputDetails != null) {
      _nonTextOutput = true;
    }
    if (data['serviceTier'] != null) {
      final tier = data['serviceTier'];
      if (tier is! String || _tier != null && _tier != tier) _additional = true;
      if (tier is String) _tier = tier;
    }
    _reportedTotal = _count(data, 'totalTokenCount') ?? _reportedTotal;
    return TokenUsage(
      promptTokens: input,
      completionTokens: output,
      totalTokens: input + output,
      cachedTokens: _cached,
      requestStartedAt: requestStartedAt,
      audioPromptTokens: _audio ?? (hasAudioInput ? null : 0),
      audioCachedTokens:
          _cachedAudio ??
          (_cached == 0 || (!hasAudioInput && (_audio ?? 0) == 0) ? 0 : null),
      costEstimateQualified:
          _prompt != null &&
          _completion != null &&
          _cached <= input &&
          !_additional &&
          !_nonTextOutput &&
          !_invalidModalities &&
          (_tier == null || _tier == 'STANDARD') &&
          (_reportedTotal == null || _reportedTotal == input + output),
    );
  }
}

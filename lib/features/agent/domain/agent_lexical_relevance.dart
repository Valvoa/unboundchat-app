// SPDX-License-Identifier: MIT
/// Lexical relevance tokenization shared by memory hydration ranking
/// (`AgentMemoryRepository`) and on-demand history search
/// (`AgentSearchHistoryCapability`).
///
/// Deliberately simple and dependency-free: lowercase, keep Unicode
/// letters/digits, drop very short tokens and common English stop words, and
/// bigram-split unsegmented scripts (CJK/Thai) so text without word separators
/// still produces comparable tokens. Extracted verbatim so both call sites rank
/// identically; the memory-repository tests guard this behavior.
library;

/// Unicode letters/digits so non-Latin queries and text can match; `\p{L}\p{N}`
/// keeps Cyrillic, Greek, Arabic, Hebrew, CJK, and Indic text tokenizable
/// instead of producing zero tokens.
final RegExp _relevanceTokenPattern = RegExp(r'[\p{L}\p{N}]+', unicode: true);

const Set<String> agentRelevanceStopWords = {
  'and',
  'are',
  'but',
  'can',
  'for',
  'from',
  'how',
  'into',
  'not',
  'now',
  'our',
  'the',
  'this',
  'that',
  'then',
  'there',
  'use',
  'was',
  'what',
  'when',
  'with',
  'you',
  'your',
};

/// Tokenizes [value] into a de-duplicated set of lowercase relevance tokens.
Set<String> agentRelevanceTokens(String value) =>
    agentRelevanceTokenList(value).toSet();

/// Tokenizes [value] into an ordered list of lowercase relevance tokens,
/// preserving duplicates so callers can weight by term frequency.
List<String> agentRelevanceTokenList(String value) {
  final normalized = value.toLowerCase();
  final tokens = <String>[];
  for (final match in _relevanceTokenPattern.allMatches(normalized)) {
    final token = match.group(0)!;
    if (agentUsesUnsegmentedScript(token)) {
      // CJK/Thai text has no word separators, so a whole clause matches as one
      // run; character bigrams stand in for words when comparing tokens.
      if (token.length == 1) {
        tokens.add(token);
      } else {
        for (var i = 0; i + 1 < token.length; i += 1) {
          tokens.add(token.substring(i, i + 2));
        }
      }
      continue;
    }
    if (token.length < 3 || agentRelevanceStopWords.contains(token)) continue;
    tokens.add(token);
  }
  return tokens;
}

/// Whether [token] contains code units from a script that is not segmented by
/// whitespace (CJK ideographs/kana, Hangul, or Thai).
bool agentUsesUnsegmentedScript(String token) {
  for (final code in token.codeUnits) {
    final isCjk =
        (code >= 0x2E80 && code <= 0x9FFF) || // radicals, kana, unified CJK
        (code >= 0xAC00 && code <= 0xD7AF) || // Hangul syllables
        (code >= 0xF900 && code <= 0xFAFF); // CJK compatibility
    final isThai = code >= 0x0E00 && code <= 0x0E7F;
    if (isCjk || isThai) return true;
  }
  return false;
}

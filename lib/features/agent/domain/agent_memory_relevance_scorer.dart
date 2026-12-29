// SPDX-License-Identifier: MIT
import 'agent_lexical_relevance.dart';

/// Scores agent memories for hydration relevance and duplicate detection.
///
/// Implementations must return higher [score] values for more relevant
/// memories and keep [similarity] symmetric and bounded to the range 0 to 1.
abstract interface class AgentMemoryRelevanceScorer {
  double score(String query, {required String title, required String content});

  double similarity(String textA, String textB);
}

/// Dependency-free relevance scoring based on shared lexical tokens.
class LexicalRelevanceScorer implements AgentMemoryRelevanceScorer {
  const LexicalRelevanceScorer();

  @override
  double score(String query, {required String title, required String content}) {
    final queryTokens = agentRelevanceTokens(query);
    final titleTokens = agentRelevanceTokens(title);
    final contentTokens = agentRelevanceTokens(content);
    var score = 0.0;
    for (final token in queryTokens) {
      if (titleTokens.contains(token)) score += 3;
      if (contentTokens.contains(token)) score += 1;
    }
    return score;
  }

  @override
  double similarity(String textA, String textB) {
    final tokensA = agentRelevanceTokens(textA);
    final tokensB = agentRelevanceTokens(textB);
    if (tokensA.isEmpty || tokensB.isEmpty) return 0;
    final union = tokensA.union(tokensB);
    if (union.isEmpty) return 0;
    return tokensA.intersection(tokensB).length / union.length;
  }
}

// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../../core/database/database.dart';
import '../../domain/agent_lexical_relevance.dart';

// Select lexical candidates before applying the row cap. A larger recency
// window alone would still lose an older exact match as memory grows. The
// injected scorer remains authoritative after this bounded SQL shortlist.
Expression<int> memoryCandidateRelevance(
  $AgentMemoriesTable table,
  List<String> tokens,
) {
  Expression<int> score = const Constant(0);
  for (final token in tokens) {
    // NativeDatabase's regexp uses Dart RegExp, like the final tokenizer.
    // A bigram from a CJK/Thai run may match inside a longer letter run.
    // A two-letter bigram can come from a mixed-script run such as "ab漢".
    final escaped = RegExp.escape(token);
    final pattern = agentUsesUnsegmentedScript(token) && token.length > 1
        ? escaped
        : token.length == 2
        ? r'(?<![\p{L}\p{N}])(?=[\p{L}\p{N}]*[\u{2E80}-\u{9FFF}\u{AC00}-\u{D7AF}\u{F900}-\u{FAFF}\u{0E00}-\u{0E7F}])[\p{L}\p{N}]*' +
              escaped +
              r'[\p{L}\p{N}]*(?![\p{L}\p{N}])'
        : r'(?<![\p{L}\p{N}])' + escaped + r'(?![\p{L}\p{N}])';
    score =
        score +
        CaseWhenExpression<int>(
          cases: [
            CaseWhen(
              table.title.regexp(pattern, caseSensitive: false, unicode: true),
              then: const Constant(3),
            ),
          ],
          orElse: const Constant(0),
        ) +
        CaseWhenExpression<int>(
          cases: [
            CaseWhen(
              table.summary.regexp(
                pattern,
                caseSensitive: false,
                unicode: true,
              ),
              then: const Constant(1),
            ),
          ],
          orElse: const Constant(0),
        );
  }
  return score;
}

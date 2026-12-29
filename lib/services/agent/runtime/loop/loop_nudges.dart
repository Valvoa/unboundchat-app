// SPDX-License-Identifier: MIT
// These strings mirror the Hermes loop's model-facing recovery prompts.
const maxIterationsSummaryRequest =
    "You've reached the maximum number of tool-calling iterations allowed. Please provide a final response "
    'summarizing what you\'ve found and accomplished so far, without calling any more tools.';
const lengthContinuationOutputLimit =
    '[System: Your previous response was truncated by the output length limit. Continue exactly '
    'where you left off. Do not restart or repeat prior text. Finish the answer directly.]';
const lengthContinuationNetworkStub =
    '[System: The previous response was cut off by a network error mid-stream — a transport '
    'interruption, NOT a change in your capabilities. Your tools are still fully available; call '
    'them as normal and ignore any earlier claim that you lack tool access. Continue the task '
    'from where you left off. Do not restart or repeat prior text.]';
const lengthContinuationDroppedToolsPrefix =
    '[System: Your previous tool call ';
String lengthContinuationDroppedTools(List<String> names) =>
    '$lengthContinuationDroppedToolsPrefix(${names.take(3).join(', ')}) was too large and '
    'the stream timed out before it could be delivered. Do NOT retry the same tool call '
    'with the same large content. Instead, break the content into multiple smaller tool '
    'calls (e.g. use multiple patch calls or write smaller files). Each tool call\'s '
    'arguments must be under ~8K tokens to avoid stream timeouts. The cut was a transport '
    'interruption, not a capability change — your tools remain fully available.]';
const codexIncompleteNudge =
    '[System: Your previous response contained only internal reasoning and never produced a '
    'visible answer or tool call. Do not keep thinking. Produce your final answer as plain text '
    'now (or make the tool call you were planning).]';
const droppedToolcallNudge =
    'Your previous turn indicated a tool call but none was included. Do not narrate a plan or '
    'restate intent — issue the actual tool call now to continue the task.';
const emptyToolResponseNudge =
    'You just executed tool calls but returned an empty response. Please process the tool '
    'results above and continue with the task.';
const failedTurnNotice =
    'Your request was not processed. Send it again if you still want me to carry it out.';
const partialFailedTurnNotice =
    'This turn did not complete. Some actions may already have run; verify their effects '
    'before resending.';
String iterationCapNoSummaryNotice(int limit) =>
    "I ran out of steps for this turn ($limit tool calls) before finishing, and couldn't "
    'produce a summary. Send `continue` to keep going, or raise `max_iterations` in your config.';
const interruptedReadResult =
    '{"interrupted":true,"note":"The app stopped before this finished. It is safe to call again."}';
const interruptedWriteResult =
    '{"interrupted":true,"outcome":"unknown","note":"The app stopped while this action was running. Its outcome is unknown — verify the current state before retrying it. Do not assume it succeeded or failed."}';
const cancelledReadResult =
    '{"cancelled":true,"note":"Stopped by the user before this finished."}';
const cancelledWriteResult =
    '{"cancelled":true,"outcome":"unknown","note":"Stopped by the user while this action was running. It may or may not have taken effect — check before retrying."}';

/// Appends one continuation fragment to the answer assembled so far.
///
/// Hermes agent/conversation_loop.py `_join_truncated_parts`: the
/// fragments are joined as sent, with a newline only where two fragments
/// would otherwise glue a word together.
String joinTruncatedParts(String joined, String part) {
  final glued =
      joined.isNotEmpty &&
      part.isNotEmpty &&
      !_whitespace.hasMatch(joined[joined.length - 1]) &&
      !_whitespace.hasMatch(part[0]);
  return glued ? '$joined\n$part' : '$joined$part';
}

final _whitespace = RegExp(r'\s');

/// Hermes' tool list in the stalled tool-call warning: the first three names,
/// then how many more (Hermes writes `, +N more`; the count stays
/// language-neutral here).
String formatDroppedToolNames(List<String> names) {
  final shown = names.take(3).join(', ');
  return names.length > 3 ? '$shown, +${names.length - 3}' : shown;
}

/// Hermes' English warning, used where no localization is wired in.
String stalledToolCallNoticeEnglish(String tools) =>
    '⚠ Stream stalled mid tool-call ($tools); the action was not executed. '
    'Ask me to retry if you want to continue.';

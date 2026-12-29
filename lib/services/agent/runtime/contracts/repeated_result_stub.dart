// SPDX-License-Identifier: MIT
/// The guardrail's replacement for an identical repeated tool result.
///
/// The model already holds the full result under the first call's id, so the
/// stub (plus any guardrail notice after it) is plain text on purpose. Result
/// parsers must treat it as "no new page", never as a malformed delivery.
String repeatedResultStub(String firstCallId) =>
    '$_prefix$firstCallId; use that result instead of repeating the full '
    'output.]';

/// Whether [content] starts with the stub from [repeatedResultStub].
bool isRepeatedResultStub(String content) =>
    content.trimLeft().startsWith(_prefix);

const _prefix = '[Same result as tool call ';

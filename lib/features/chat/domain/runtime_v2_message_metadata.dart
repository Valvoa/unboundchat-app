// SPDX-License-Identifier: MIT
/// Matches the `agentRuntimeVersion` key the v2 facade writes with
/// `jsonEncode`. A quote inside a JSON string value is always escaped, so an
/// unescaped `"agentRuntimeVersion":2` preceded by `{` or `,` can only be the
/// top-level key itself, never user text stored elsewhere in the metadata.
final _runtimeV2Marker = RegExp(r'[{,]"agentRuntimeVersion":2[,}]');

/// Whether a message row was written by agent runtime v2.
///
/// The check is a pure pattern match, so it never throws and never needs a
/// catch: malformed or legacy metadata simply reads as "not v2".
bool isRuntimeV2MessageRequestMetadata(String? requestMetadata) =>
    requestMetadata != null && _runtimeV2Marker.hasMatch(requestMetadata);

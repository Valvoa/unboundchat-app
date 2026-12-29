// SPDX-License-Identifier: MIT
/// Public OpenRouter API surface.
///
/// This file is a thin barrel that re-exports every symbol other code
/// imports from `package:unboundchat/services/api/openrouter_service.dart`.
/// The actual `OpenRouterService` class, its data models, and the
/// streaming machinery live one directory deeper under
/// `lib/services/api/openrouter/`:
///
/// - `openrouter_client.dart` — `OpenRouterService` + data models + Dio
///   setup + retry loop + non-streaming HTTP methods.
/// - `openrouter_request_builder.dart` — pure builder for the
///   `streamMessage` request body.
/// - `openrouter_response_decoder.dart` — JSON map → `StreamingChunk`
///   decoder (stateful per-stream).
/// - `sse_parser.dart` — byte stream → SSE event JSON maps.
///
/// Consumers should keep importing from this path; the re-export
/// preserves every symbol they previously referenced. See
/// `docs/tool_execution.md` for how these modules wire together inside
/// the agentic-tool-call loop.
library;

export 'openrouter/openrouter_client.dart';
export 'openrouter/openrouter_errors.dart' show OpenRouterHttpAccessDenied;

export '../privacy/ai_transfer_consent_scope.dart'
    show AiTransferPurpose, AiTransferData;

export '../privacy/ai_transfer_consent.dart' show AiTransferConsentOperation;

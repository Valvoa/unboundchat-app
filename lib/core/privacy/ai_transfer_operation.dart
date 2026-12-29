// SPDX-License-Identifier: MIT
/// Opaque in-memory authority carried across feature-domain dispatch boundaries.
/// Implementations are validated by the AI admission service; this marker must
/// never be serialized into tool arguments, persistence, or provider payloads.
abstract interface class AiTransferOperation {}

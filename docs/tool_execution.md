# Tool execution

Model tool calls in Agent Mode run through the durable runtime. Start with
[TurnLoopImpl](../lib/services/agent/runtime/loop/turn_loop.dart), rather than
the older chat streaming classes.

## Registry and execution

[buildRuntimeToolFamilies](../lib/services/agent/runtime/tools/runtime_tool_families.dart)
composes the shipped families, including files, web, memory, browser, device,
SSH, MCP connectors, delegation, scheduling, and code execution.
[RuntimeToolRegistry](../lib/services/agent/runtime/tools/tool_registry_impl.dart)
builds the available tool surface for the request; advertisement can be eager
or use deferred native discovery. A model-visible name alone grants no authority.
[PromptAssembler](../lib/services/agent/runtime/prompt/prompt_assembler.dart)
builds and freezes prompt tiers; the old hidden tool-prompt constant and
`SkillFlags` registry are gone.

A turn follows this path:

1. The turn loop requests a model reply using its tool surface.
2. [ToolRoundExecutor](../lib/services/agent/runtime/loop/tool_round_executor.dart)
   validates the round and durably appends the assistant's tool calls through
   [SessionStore](../lib/services/agent/runtime/contracts/session_store.dart)
   before any tool executes. A failed assistant write stops execution.
3. [RuntimeToolDispatcherImpl](../lib/services/agent/runtime/loop/tool_dispatcher.dart)
   resolves registered bindings and invokes the capability gateway. The
   [orchestrator bridge](../lib/services/agent/orchestrator/runtime_v2_bridge.dart)
   retains permission, cancellation, and external-action wait handling.
4. The round persists tool outcomes, then the loop requests the next reply or
   returns a terminal outcome. Permission pauses have durable resume handling.

Limits come from the request policy and work budget, not a universal 12-call
cap. Distinct successful `execute_code`-only rounds refund the model iteration
count; cancellation and paid budgets still apply. Errors, refused admission,
and permission pauses have separate handling; do not assume every failure
becomes an ordinary `{error: ...}` result followed by another model request.

## Persistence and diagnostics

The active runtime persists session messages and tool results, rather than
keeping only an in-memory transcript plus run-step audit rows. Diagnostic
traces must exclude raw arguments, results, prompts, credentials, and file
contents; see the diagnostics contract.

The chat streaming code still contains
[ToolCallAggregator](../lib/services/chat/streaming/tool_call_aggregator.dart),
which writes each iteration's calls to `Messages.toolCalls` and the accumulated
calls to the final assistant message. Its stored calls use the wire shape
`{id, type, function: {name, arguments}}` from
[ToolCall.toJson](../lib/services/tools/tool_models.dart). This persistence
helper is not the active Agent Mode registry or execution loop.
[ToolCallBubble](../lib/features/chat/presentation/widgets/tool_call_bubble.dart)
validates the nested function names; malformed JSON emits
`chatToolCallsDecodeDegraded` and renders no calls.

For targeted verification, locate runtime tests under
[test/unit/services/agent/runtime](../test/unit/services/agent/runtime/) and
run them with `flutter test`.

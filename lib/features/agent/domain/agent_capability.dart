// SPDX-License-Identifier: MIT
import '../../../core/privacy/ai_transfer_operation.dart';
import '../../../core/database/database.dart' show AgentRun;
import '../../../core/errors/exceptions.dart';
import '../../../services/cost/cost_reservation_ledger.dart'
    show GenerationAdmissionReservation;
import '../../../services/privacy/ai_transfer_client_admission.dart'
    show AiTransferAdmissionFailure;
import 'agent_permission.dart';

/// Which runtime tier(s) a capability is advertised to.
///
/// The same capability kernel now backs both the agentic run loop and normal
/// chat tool-calling. [chat] capabilities are advertised only to normal chat
/// turns, [agent] capabilities only to agentic runs, and [both] to either.
/// Existing capabilities default to [agent] so the historical agentic-only
/// tool surface is unchanged unless a definition opts in explicitly.
enum AgentCapabilityTier { chat, agent, both }

const agentCapabilityExecutionScopeMissingErrorType =
    'capability_execution_scope_missing';
const agentCapabilityTierMismatchErrorType = 'capability_tier_mismatch';
const agentCapabilityNotAdvertisedErrorType = 'capability_not_advertised';
const agentCapabilityExecutionBoundaryErrorTypes = <String>{
  agentCapabilityExecutionScopeMissingErrorType,
  agentCapabilityTierMismatchErrorType,
  agentCapabilityNotAdvertisedErrorType,
};

/// Immutable authority snapshot for one model turn's capability executions.
///
/// A capability being present in the process-wide kernel is not authority to
/// execute it. Callers must bind every dispatch to both the active runtime tier
/// and the exact names advertised to that model turn.
class AgentCapabilityExecutionScope {
  AgentCapabilityExecutionScope({
    required this.runtimeTier,
    required Iterable<String> advertisedCapabilityNames,
  }) : advertisedCapabilityNames = Set.unmodifiable(advertisedCapabilityNames);

  final AgentCapabilityTier runtimeTier;
  final Set<String> advertisedCapabilityNames;

  bool advertises(String capabilityName) =>
      advertisedCapabilityNames.contains(capabilityName);
}

/// Whether a capability's executor performs any write to workspace, project,
/// connector, memory, or other persistent/external state.
///
/// [pureRead] capabilities are safe to execute in parallel with any other
/// [pureRead] capability (and safe to run concurrently with themselves).
/// [sideEffecting] capabilities are not — they must be serialized (or at least
/// not assumed parallel-safe) relative to any other capability that could
/// observe or race with their effects. The orchestrator uses this metadata as
/// one input to parallel-safety scheduling, alongside family and permission
/// guards.
enum AgentCapabilityPurity { pureRead, sideEffecting }

/// Coarse cost/latency classification for a capability, used later for
/// progressive tool disclosure and cost-aware planning.
///
/// [cheap] = local metadata/computation only (no I/O beyond local DB reads, no
/// parsing of large content). [moderate] = local content processing (file
/// parsing, table transforms, document extraction, no network). [expensive] =
/// network- or model-backed (web search/fetch, connector network calls,
/// browser automation, OCR).
enum AgentCapabilityCostClass { cheap, moderate, expensive }

/// The kind of argument content a tool sends off the device.
enum AgentEgressKind {
  /// A destination URL, including its path and query, leaves the device.
  url,

  /// Search text or filters leave the device for a search provider.
  searchQuery,

  /// Field values or selected form content leave the device through a page.
  browserInput,

  /// Selected file contents or bytes leave the device.
  upload,

  /// Request data leaves the device for a remote service.
  requestBody,

  /// Request header values leave the device for a remote service.
  headers,

  /// Caller-supplied instructions leave the parent for a child run.
  delegatedTask,

  /// Mutation content or a selected target leaves the device for a connector.
  connectorWrite,
}

/// Immutable description of one argument whose content a tool transmits.
class AgentEgressField {
  /// Declares the schema property and the kind of content it transmits.
  const AgentEgressField({required this.argument, required this.kind});

  /// JSON-schema property name, or dotted nested path such as `fields.value`.
  ///
  /// A file, draft, or target handle denotes the content it resolves to.
  final String argument;

  /// The kind of content transmitted by the tool.
  final AgentEgressKind kind;
}

/// A safe, app-owned action the local agent runtime may execute.
///
/// Capability definitions can be exposed to planners or model tool-calling
/// flows later, but execution always routes through the local kernel instead
/// of a shell or downloaded code.
class AgentCapabilityDefinition {
  const AgentCapabilityDefinition({
    required this.name,
    required this.description,
    required this.parameters,
    required this.requiredPermissionCategory,
    required this.purity,
    required this.costClass,
    List<AgentPermissionCategory>? requiredPermissionCategories,
    this.tier = AgentCapabilityTier.agent,
    this.egress = const [],
  }) : _requiredPermissionCategories = requiredPermissionCategories;

  /// Argument content transmitted off the device by the tool itself.
  ///
  /// An empty list asserts that no argument is transmitted. Model/provider
  /// traffic is out of scope and governed by the user's model choice.
  final List<AgentEgressField> egress;

  final String name;
  final String description;
  final Map<String, dynamic> parameters;
  final AgentPermissionCategory requiredPermissionCategory;
  final AgentCapabilityPurity purity;
  final AgentCapabilityCostClass costClass;
  final List<AgentPermissionCategory>? _requiredPermissionCategories;

  /// The runtime tier(s) this capability is advertised to. Defaults to
  /// [AgentCapabilityTier.agent] so pre-existing capabilities stay
  /// agentic-only; chat-tier capabilities opt in with
  /// [AgentCapabilityTier.chat] (or [AgentCapabilityTier.both] to serve both).
  final AgentCapabilityTier tier;

  List<AgentPermissionCategory> get requiredPermissionCategories {
    return _requiredPermissionCategories ?? [requiredPermissionCategory];
  }

  Map<String, dynamic> toToolJson() => {
    'type': 'function',
    'function': {
      'name': name,
      'description': description,
      'parameters': parameters,
    },
  };

  /// Coarse grouping derived from this capability's name prefix. Used by the
  /// orchestrator to trim the advertised tool set per run.
  AgentCapabilityFamily get family => agentCapabilityFamilyForName(name);
}

/// Coarse capability grouping used to trim the advertised tool set per run.
///
/// Derived from the `agent_<family>_…` name prefix (see
/// [agentCapabilityFamilyForName]) so it stays in sync with registrations
/// automatically. Only [project] and [connector] have a reliable run-start
/// signal for exclusion (an attached project / a linked connector account);
/// every other family — including [core] for anything unrecognized — is
/// always advertised, erring toward inclusion because a missing tool is worse
/// than a slightly larger payload.
enum AgentCapabilityFamily {
  workspace,
  project,
  connector,
  web,
  browser,
  memory,
  ssh,
  mcp,
  core,
}

/// Classifies a capability [name] into an [AgentCapabilityFamily] from its
/// `agent_<family>_…` prefix. Unrecognized names fall back to
/// [AgentCapabilityFamily.core] so they are never accidentally hidden.
AgentCapabilityFamily agentCapabilityFamilyForName(String name) {
  if (name.startsWith('agent_workspace_')) {
    return AgentCapabilityFamily.workspace;
  }
  if (name.startsWith('agent_project_')) {
    return AgentCapabilityFamily.project;
  }
  if (name.startsWith('agent_connector_')) {
    return AgentCapabilityFamily.connector;
  }
  if (name.startsWith('agent_web_') || name == 'agent_fetch_url') {
    return AgentCapabilityFamily.web;
  }
  if (name.startsWith('agent_browser_')) {
    return AgentCapabilityFamily.browser;
  }
  if (name.startsWith('agent_memory_')) {
    return AgentCapabilityFamily.memory;
  }
  if (name.startsWith('agent_skill_')) {
    return AgentCapabilityFamily.memory;
  }
  if (name.startsWith('agent_ssh_')) {
    return AgentCapabilityFamily.ssh;
  }
  if (name.startsWith('agent_mcp_')) {
    return AgentCapabilityFamily.mcp;
  }
  return AgentCapabilityFamily.core;
}

class AgentCapabilityCall {
  AgentCapabilityCall({
    required this.run,
    required this.name,
    required this.arguments,
    required this.executionScope,
    this.toolCallId,
    this.resumesPausedCall = false,
    this.modelId,
    this.modelSupportsVision = false,
    this.modelSupportsFiles = false,
    this.modelSupportsZdr = false,
    this.zdrEnabled = false,
    this.isCancelled,
    this.cancellationSignal,
    this.requestIsCurrent,
    this.requireRequestCurrent,
    this.transferOperation,
    this.trustedUrlFetchHosts = const <String>{},
    this.onStepStarted,
    this.onStepFinished,
    this.delegateTask,
    this.budgetParent,
    this.preparedEgressBytes = const {},
  });

  final AgentRun run;
  final String name;
  final Map<String, dynamic> arguments;

  /// The kernel rejects a null scope; nullable only to exercise that fail-closed
  /// boundary directly in tests.
  final AgentCapabilityExecutionScope? executionScope;

  /// The model's tool-call id, stable across a restart resume of the same
  /// call; null when the caller has none. Never part of serialized arguments.
  final String? toolCallId;

  /// True only on a strict resume whose saved pause matches this run, call id,
  /// capability and arguments. Never part of serialized arguments.
  final bool resumesPausedCall;
  final String? modelId;
  final bool modelSupportsVision;
  final bool modelSupportsFiles;
  final bool modelSupportsZdr;
  final bool zdrEnabled;
  final bool Function()? isCancelled;

  /// Completes when the owning run is cancelled. Side-effecting transports use
  /// this to abort work that is already awaiting an external provider.
  final Future<void>? cancellationSignal;

  /// Immutable AI request authority; never serialized as capability arguments.
  final bool Function()? requestIsCurrent;
  final void Function()? requireRequestCurrent;

  /// Parent request authority; never part of serialized capability arguments.
  final AiTransferOperation? transferOperation;
  final Set<String> trustedUrlFetchHosts;
  final void Function(int stepId)? onStepStarted;
  final void Function(int stepId)? onStepFinished;
  final AgentDelegateTaskHandler? delegateTask;

  /// The live budget admission of the send or agent turn this call runs in.
  /// A paid capability admits its own hold against it, so the caller's own
  /// unknown cost does not refuse it; never part of serialized arguments.
  final GenerationAdmissionReservation? budgetParent;

  /// Content read before approval. Executors must send these same bytes.
  final Map<String, List<int>> preparedEgressBytes;

  void throwIfCancelled() {
    if (isCancelled?.call() ?? false) {
      throw const AgentCapabilityCancelledException();
    }
  }
}

typedef AgentDelegateTaskHandler =
    Future<AgentCapabilityResult> Function({
      required AgentRun parentRun,
      required String task,
      required String expectedOutput,
      required List<String> toolGroups,
    });

class AgentCapabilityResult {
  const AgentCapabilityResult({
    required this.data,
    this.error,
    this.imageAttachments = const [],
    this.admissionFailure,
    this.faultCode,
    this.faultStage,
    this.errorCause,
    this.errorOrigin,
    this.policyDenied = false,
    this.unknownEffect = false,
    this.attempt = 1,
  });

  factory AgentCapabilityResult.ok(
    Map<String, dynamic> data, {
    List<AgentCapabilityImageAttachment> imageAttachments = const [],
  }) {
    return AgentCapabilityResult(
      data: data,
      imageAttachments: imageAttachments,
    );
  }

  factory AgentCapabilityResult.failure(String error) {
    return AgentCapabilityResult(data: {'error': error}, error: error);
  }

  final Map<String, dynamic> data;
  final String? error;
  final List<AgentCapabilityImageAttachment> imageAttachments;

  /// Actual internal refusal; user-provided result data cannot supply authority.
  final AiTransferAdmissionFailure? admissionFailure;

  /// Stable cause metadata, kept separate from deliberate model-facing prose.
  final String? faultCode;

  /// Stable fault stage name.
  final String? faultStage;

  /// Private cause before model-facing error substitution.
  final String? errorCause;

  /// Stable failure location.
  final String? errorOrigin;

  /// Policy denials are reported; user denials are not faults.
  final bool policyDenied;

  /// A deadline may leave an effect unsettled.
  final bool unknownEffect;

  /// Final executor attempt, starting at one.
  final int attempt;

  bool get hasError => error != null;
}

class AgentCapabilityImageAttachment {
  const AgentCapabilityImageAttachment({
    required this.base64Data,
    required this.mimeType,
    required this.fileName,
  });

  final String base64Data;
  final String mimeType;
  final String fileName;
}

abstract class AgentCapabilityExecutor {
  AgentCapabilityDefinition get definition;

  Future<AgentCapabilityResult> execute(AgentCapabilityCall call);
}

class AgentCapabilityCancelledException
    with LoggableError
    implements Exception {
  const AgentCapabilityCancelledException();

  @override
  String get errorCode => AppErrorCode.agentCapabilityCancelled;
}

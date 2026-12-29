// SPDX-License-Identifier: MIT
import 'runtime/contracts/run_context_registry.dart';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/errors/exceptions.dart';
import '../../core/database/database.dart';
import '../../core/database/tables.dart' show AgentRunStatus;
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/identity_pinned_reader.dart';
import '../../features/agent/data/providers/agent_chat_settings_provider.dart';
import '../../features/agent/data/repositories/agent_run_repository.dart';
import '../../features/agent/domain/agent_chat_settings.dart';
import '../../features/agent/domain/agent_capability.dart';
import '../../features/agent/domain/agent_external_action_draft.dart';
import '../../features/agent/domain/agent_permission.dart';
import '../../features/agent/domain/agent_private_context.dart';
import '../../features/connectors/data/mcp_server_repository.dart';
import '../../features/chat/presentation/providers/chat_providers.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../mcp/mcp_http_client.dart';

final agentPermissionServiceProvider = Provider<AgentPermissionService>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final liveRef = ref.read(identityPinnedReaderProvider(identity));
  return AgentPermissionService(
    ref.watch(agentRunRepositoryProvider),
    accountScope: identity.namespace ?? 'guest',
    onAllowed: (runId) {
      final scope = ref.read(runtimeRunContextRegistryProvider).lookup(runId);
      scope?.analytics?.permissionAllowed = true;
    },
    requireCurrent: () => liveRef.read(localDataIdentityProvider),
    currentSettings: (run) async {
      String? overrideJson;
      if (run.conversationId case final id?) {
        final conversation = await liveRef
            .read(conversationRepositoryProvider)
            .getConversation(id);
        if (conversation == null || conversation.isDeleted) {
          throw const AgentChatSettingsUnavailableException();
        }
        overrideJson = conversation.agentSettings;
      }
      final settings = await liveRef
          .read(agentChatSettingsResolverProvider)
          .resolve(overrideJson);
      liveRef.read(localDataIdentityProvider);
      return settings;
    },
    // Read lazily: only MCP calls need the registry, and building it opens
    // preferences storage for every permission-service consumer otherwise.
    mcpToolLookup: (serverId, tool) =>
        ref.read(mcpServerRepositoryProvider).cachedTool(serverId, tool),
    mcpServerNameLookup: (serverId) =>
        ref.read(mcpServerRepositoryProvider).cachedServerName(serverId),
  );
});

/// Digest URL provenance so run metadata never stores page addresses.
String? agentObservedUrlDigest(Object? value) {
  if (value is! String || value.length > 2048) return null;
  final uri = Uri.tryParse(value);
  if (uri == null ||
      (uri.scheme.toLowerCase() != 'http' &&
          uri.scheme.toLowerCase() != 'https') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  final normalized = Uri(
    scheme: uri.scheme.toLowerCase(),
    host: uri.host.toLowerCase(),
    port:
        (uri.scheme.toLowerCase() == 'http' && uri.port == 80) ||
            (uri.scheme.toLowerCase() == 'https' && uri.port == 443)
        ? 0
        : uri.hasPort
        ? uri.port
        : 0,
    path: uri.path,
    query: uri.hasQuery ? uri.query : null,
  );
  return sha256
      .convert(utf8.encode(normalized.toString()))
      .toString()
      .substring(0, 32);
}

List<String> agentObservedUrlDigestsInText(String text) {
  final digests = <String>[];
  for (final match in RegExp(
    r'https?://[^\s<>"\x27]+',
    caseSensitive: false,
  ).allMatches(text).take(200)) {
    final url = match.group(0)!.replaceFirst(RegExp(r'[.,;!?)}\]]+$'), '');
    final digest = agentObservedUrlDigest(url);
    if (digest != null && !digests.contains(digest)) digests.add(digest);
  }
  return digests;
}

List<String> agentObservedUrlDigestsInPayload(Object? payload) {
  final digests = <String>[];
  var characters = 0;
  void scan(Object? value, int depth) {
    if (depth > 12 || digests.length >= 200 || characters >= 100000) return;
    if (value is String) {
      final remaining = 100000 - characters;
      final segment = value.length > remaining
          ? value.substring(0, remaining)
          : value;
      characters += segment.length;
      for (final digest in agentObservedUrlDigestsInText(segment)) {
        if (!digests.contains(digest)) digests.add(digest);
        if (digests.length >= 200) break;
      }
    } else if (value is Map) {
      for (final child in value.values.take(500)) {
        scan(child, depth + 1);
        if (digests.length >= 200 || characters >= 100000) break;
      }
    } else if (value is List) {
      for (final child in value.take(500)) {
        scan(child, depth + 1);
        if (digests.length >= 200 || characters >= 100000) break;
      }
    }
  }

  scan(payload, 0);
  return digests;
}

List<String> mergeAgentObservedUrlDigests(
  Object? previous,
  Iterable<String> newlyObserved,
) {
  final validDigest = RegExp(r'^[0-9a-f]{32}$');
  final recent = newlyObserved.where(validDigest.hasMatch).take(200).toSet();
  final previousRecent = previous is List
      ? previous.reversed.take(2000).toList().reversed
      : const <Object>[];
  final combined = <String>{
    for (final value in previousRecent)
      if (value is String &&
          validDigest.hasMatch(value) &&
          !recent.contains(value))
        value,
    ...recent,
  };
  return combined.toList().reversed.take(2000).toList().reversed.toList();
}

/// Evaluates and persists per-run permission decisions for agent capabilities.
class AgentPermissionService {
  AgentPermissionService(
    this._runRepository, {
    this.onAllowed,
    DateTime Function()? clock,
    String accountScope = 'guest',
    Future<AgentChatSettings> Function(AgentRun run)? currentSettings,
    void Function()? requireCurrent,
    McpTool? Function(String serverId, String toolName)? mcpToolLookup,
    String? Function(String serverId)? mcpServerNameLookup,
  }) : _clock = clock ?? DateTime.now,
       _accountScope = accountScope,
       _currentSettings = currentSettings,
       _requireCurrent = requireCurrent,
       _mcpToolLookup = mcpToolLookup,
       _mcpServerNameLookup = mcpServerNameLookup;

  final Future<AgentChatSettings> Function(AgentRun run)? _currentSettings;
  final void Function()? _requireCurrent;
  final DateTime Function() _clock;
  final String _accountScope;
  final McpTool? Function(String serverId, String toolName)? _mcpToolLookup;
  final String? Function(String serverId)? _mcpServerNameLookup;

  final void Function(int runId)? onAllowed;
  final AgentRunRepository _runRepository;
  final Map<String, Map<String, dynamic>> _pendingEgressPreviews = {};

  /// The preview is durable only while the request is pending. It contains
  /// bounded private data, so it must not survive a decision.
  static const egressPreviewMetadataKey = 'agentEgressApprovalPreview';

  /// Resolve live authority at admission, while keeping payload-bound decisions.
  Future<AgentRun> refreshForAdmission(AgentRun run) async {
    _requireCurrent?.call();
    run = await _runRepository.getRun(run.id);
    _requireCurrent?.call();
    final resolve = _currentSettings;
    final decoded = _runRepository.decodeMetadataWithValidity(run.metadata);
    final state = AgentPermissionState.fromRunMetadata(decoded.metadata);
    // Legacy and malformed permission states retain their original fail-closed
    // policy. A settings read cannot repair or promote invalid run metadata.
    final raw = decoded.metadata[agentPermissionsMetadataKey];
    if (resolve == null ||
        decoded.isMalformed ||
        state.autonomy == null ||
        raw is! Map ||
        AgentAutonomyMode.tryFromJson(raw['autonomy']) == null) {
      return run;
    }
    final settings = await bounded(
      Future<AgentChatSettings>.sync(() async {
        final settings = await resolve(run);
        _requireCurrent?.call();
        return settings;
      }),
      within: InteractionBudgets.storage,
      onTimeout: LogEvents.performanceBoundedOperationTimedOut,
      onFailure: LogEvents.agentChatSettingsLoadDegraded,
      failureCode: AppErrorCode.agentChatSettingsUnavailable,
      fields: {
        'entityKind': LogValue.token('agent_admission'),
        'runId': LogValue.count(run.id),
      },
    );
    _requireCurrent?.call();
    final mutation = await _runRepository
        .updateActivePermissionMetadataWithValidity(
          id: run.id,
          permissionClock: _clock,
          update: (decoded) {
            _requireCurrent?.call();
            if (decoded.isMalformed) return null;
            final metadata = decoded.metadata;
            final current = AgentPermissionState.fromRunMetadata(metadata);
            final raw = metadata[agentPermissionsMetadataKey];
            if (current.autonomy == null ||
                raw is! Map ||
                AgentAutonomyMode.tryFromJson(raw['autonomy']) == null) {
              return null;
            }
            final changedMode = current.autonomy != settings.autonomy;
            final safeSettings = settings.toSafeMetadata();
            if (!changedMode &&
                jsonEncode(metadata[agentChatSettingsMetadataKey]) ==
                    jsonEncode(safeSettings[agentChatSettingsMetadataKey])) {
              return null;
            }
            final seed = settings.toPermissionState();
            metadata[agentPermissionsMetadataKey] = AgentPermissionState(
              autonomy: settings.autonomy,
              // Category grants include the old seed and cannot authorize a
              // newly restricted mode. Exact-payload grants remain explicit.
              grants: changedMode ? seed.grants : current.grants,
              askFirst: changedMode ? seed.askFirst : current.askFirst,
              denials: current.denials,
              scopedGrants: current.scopedGrants,
              scopedDenials: current.scopedDenials,
              pendingRequests: current.pendingRequests,
            ).toJson();
            metadata.addAll(safeSettings);
            return metadata;
          },
        );
    _requireCurrent?.call();
    AppLogger.instance.event(
      LogEvents.settingsSnapshotObserved,
      fields: {
        'entityKind': LogValue.token('agent_admission'),
        'runId': LogValue.count(run.id),
        'phase': LogValue.token(mutation.applied ? 'updated' : 'loaded'),
        'autonomy': LogValue.name(settings.autonomy),
      },
    );
    return mutation.run;
  }

  AgentPermissionCheckResult check({
    required AgentRun run,
    required AgentCapabilityDefinition capability,
    Map<String, dynamic> arguments = const <String, dynamic>{},
    Map<String, AgentResolvedEgressContent> resolvedContent = const {},
    Set<String> trustedUrlFetchHosts = const <String>{},
    Set<String> observedUrlDigests = const <String>{},
  }) {
    final decoded = _runRepository.decodeMetadataWithValidity(run.metadata);
    final metadata = decoded.metadata;
    final permissions = decoded.isMalformed
        ? AgentPermissionState.failClosed()
        : AgentPermissionState.fromRunMetadata(metadata);
    final isSsh =
        capability.requiredPermissionCategory ==
        AgentPermissionCategory.sshAccess;
    final sshMode = decoded.isMalformed
        ? AgentAutonomyMode.askEveryTime
        : permissions.autonomy;
    final sshAction = capability.name.startsWith('agent_ssh_')
        ? capability.name.substring('agent_ssh_'.length)
        : '';
    const sshActionsNeedingApproval = {
      'exec',
      'shell_write',
      'sftp_upload',
      'sftp_mutate',
      'forward_start',
      'job_start',
      'job_stop',
      'write_file',
    };
    final sshWrites = isSsh && sshActionsNeedingApproval.contains(sshAction);
    final targetId = arguments['target_id'];
    final chatSettings = metadata['agentChatSettings'];
    final trustedTargets = chatSettings is Map
        ? chatSettings['sshTrustedTargetIds']
        : null;
    final sshTrusted =
        sshMode == AgentAutonomyMode.semiAutonomous &&
        targetId is String &&
        trustedTargets is List &&
        trustedTargets.contains(targetId);
    // The saved grant still controls target access. Only a current Agent Mode
    // run with a command that changes remote state needs a second decision.
    if (isSsh &&
        (run.runType == chatAgentRunType ||
            sshMode == null ||
            !sshWrites ||
            sshMode == AgentAutonomyMode.fullyAutonomous ||
            sshTrusted)) {
      return AgentPermissionCheckResult(
        capabilityName: capability.name,
        category: AgentPermissionCategory.sshAccess,
        decision: AgentPermissionDecision.allow,
      );
    }
    final urlFetchHost =
        capability.requiredPermissionCategories.contains(
          AgentPermissionCategory.urlFetch,
        )
        ? _urlFetchHost(arguments['url'])
        : null;
    final privateContext = AgentPrivateContextState.fromRunMetadata(
      metadata,
      isMalformed: decoded.isMalformed,
    );
    // A child may be created before its parent's taint is copied into its
    // metadata. Its own run identity still forces a fresh approval.
    final hasPrivateContext =
        privateContext.isTainted || run.parentRunId != null;
    final hasEgress = capability.egress.isNotEmpty || urlFetchHost != null;
    // A saved per-conversation SSH target grant is the explicit authority for
    // its outbound payloads. The transport checks that grant again at dispatch.
    final isGrantedSsh = isSsh && !sshWrites;
    final autonomy = permissions.autonomy;
    final confirmedDraft = _hasConfirmedDraft(
      metadata,
      capability.name,
      arguments,
    );
    final isExternalAction =
        capability.requiredPermissionCategories.contains(
          AgentPermissionCategory.connectorExternalWrite,
        ) ||
        capability.requiredPermissionCategories.contains(
          AgentPermissionCategory.browserSubmit,
        );
    final egressCategory = capability.requiredPermissionCategories.last;
    if (autonomy != null &&
        _isDraftExecution(capability.name) &&
        !confirmedDraft) {
      return AgentPermissionCheckResult(
        capabilityName: capability.name,
        category: egressCategory,
        decision: AgentPermissionDecision.deny,
      );
    }
    final mcpTool = capability.name == 'agent_mcp_call'
        ? _mcpToolLookup?.call(
            arguments['server_id']?.toString() ?? '',
            arguments['tool']?.toString() ?? '',
          )
        : null;
    final needsEgressApproval = capability.name == 'agent_mcp_call'
        ? _mcpNeedsApproval(autonomy, mcpTool)
        : switch (autonomy) {
            null => hasEgress && hasPrivateContext && !isGrantedSsh,
            AgentAutonomyMode.askEveryTime =>
              sshWrites || (hasEgress && !isGrantedSsh),
            AgentAutonomyMode.semiAutonomous =>
              sshWrites || (hasEgress && isExternalAction && !confirmedDraft),
            AgentAutonomyMode.fullyAutonomous => false,
          };
    final needsUrlApproval = switch (autonomy) {
      null =>
        urlFetchHost != null && !trustedUrlFetchHosts.contains(urlFetchHost),
      AgentAutonomyMode.askEveryTime => urlFetchHost != null,
      AgentAutonomyMode.semiAutonomous =>
        urlFetchHost != null &&
            ((!trustedUrlFetchHosts.contains(urlFetchHost) &&
                    !observedUrlDigests.contains(
                      agentObservedUrlDigest(arguments['url']),
                    )) ||
                capability.egress.any(
                  (field) =>
                      field.kind != AgentEgressKind.url &&
                      _valueAtPath(arguments, field.argument) != null,
                )),
      AgentAutonomyMode.fullyAutonomous => false,
    };
    if ((hasPrivateContext || autonomy != null) &&
        !isGrantedSsh &&
        capability.egress.any((field) {
          final handle =
              field.kind == AgentEgressKind.upload ||
              field.argument == 'file_id' ||
              field.argument == 'link_id' ||
              field.argument == 'browser_draft_id';
          return handle &&
              _valueAtPath(arguments, field.argument) != null &&
              !resolvedContent.containsKey(field.argument);
        })) {
      // Handles are not the content they name. The caller must resolve the
      // outgoing bytes first, then send those same bytes after approval.
      return AgentPermissionCheckResult(
        capabilityName: capability.name,
        category: egressCategory,
        decision: AgentPermissionDecision.deny,
      );
    }
    final scopedCategory =
        confirmedDraft &&
            autonomy != null &&
            autonomy != AgentAutonomyMode.askEveryTime
        ? null
        : needsEgressApproval
        ? egressCategory
        : needsUrlApproval
        ? AgentPermissionCategory.urlFetch
        : null;
    final outgoing = scopedCategory == null
        ? null
        : isSsh
        ? <String, dynamic>{
            ...arguments,
            for (final entry in resolvedContent.entries)
              entry.key: {
                'handle': arguments[entry.key],
                'name': entry.value.name,
                'bytes': entry.value.bytes.length,
                'sha256': sha256.convert(entry.value.bytes).toString(),
              },
          }
        : _outgoingArguments(capability, arguments, resolvedContent);
    // Display-only provenance for the approval card: an address seen in
    // neither the task nor a tool result was written by the model itself.
    final modelBuiltUrl =
        autonomy != null &&
        urlFetchHost != null &&
        !observedUrlDigests.contains(agentObservedUrlDigest(arguments['url']));
    final egressScope = outgoing == null
        ? null
        : _egressScope(run, capability, arguments, outgoing);
    final pageRead = _isPageRead(capability, arguments);
    final pageReadTaskScope =
        autonomy == AgentAutonomyMode.semiAutonomous &&
            pageRead &&
            (run.status == AgentRunStatus.running ||
                run.status == AgentRunStatus.queued)
        ? _pageReadTaskScope(run.id)
        : null;
    AgentPermissionCheckResult? firstConfirmation;
    for (final category in capability.requiredPermissionCategories) {
      final scoped = category == scopedCategory;
      var decision = scoped
          ? permissions.decisionForScope(category, egressScope!)
          : permissions.decisionFor(category);
      // Only the URL check can use this grant. Explicit denials and every
      // other permission category still take their usual path.
      if (scoped &&
          category == AgentPermissionCategory.urlFetch &&
          decision == AgentPermissionDecision.needsConfirmation &&
          pageReadTaskScope != null &&
          permissions.decisionForScope(category, pageReadTaskScope) ==
              AgentPermissionDecision.allow) {
        decision = AgentPermissionDecision.allow;
      }
      final result = AgentPermissionCheckResult(
        capabilityName: capability.name,
        category: category,
        decision: decision,
        pendingRequest: permissions.pendingFor(
          category,
          scope: scoped ? egressScope : null,
        ),
        scope: scoped ? egressScope : null,
      );
      if (decision == AgentPermissionDecision.deny) {
        return result;
      }
      if (decision == AgentPermissionDecision.needsConfirmation) {
        firstConfirmation ??= result;
      }
    }
    if (firstConfirmation != null) {
      if (egressScope != null && firstConfirmation.scope == egressScope) {
        _pendingEgressPreviews['${run.id}:$egressScope'] = {
          ..._egressPreview(capability, arguments, outgoing!, resolvedContent),
          if (pageRead) 'pageRead': true,
          'pageReadTaskScope': ?pageReadTaskScope,
          if (modelBuiltUrl) 'urlProvenance': agentUrlProvenanceModelBuilt,
        };
      }
      return firstConfirmation;
    }
    return AgentPermissionCheckResult(
      capabilityName: capability.name,
      category: capability.requiredPermissionCategory,
      decision: AgentPermissionDecision.allow,
    );
  }

  bool _mcpNeedsApproval(AgentAutonomyMode? autonomy, McpTool? tool) =>
      switch (autonomy) {
        null || AgentAutonomyMode.askEveryTime => true,
        AgentAutonomyMode.semiAutonomous =>
          tool?.readOnlyHint != true || tool?.destructiveHint == true,
        AgentAutonomyMode.fullyAutonomous => tool?.destructiveHint == true,
      };

  /// Claims an exact-payload grant once, before a remote MCP call is sent.
  Future<bool> claimMcpCallApproval({
    required AgentRun run,
    required AgentCapabilityDefinition capability,
    required Map<String, dynamic> arguments,
  }) async {
    run = await refreshForAdmission(run);
    final decoded = _runRepository.decodeMetadata(run.metadata);
    final state = AgentPermissionState.fromRunMetadata(decoded);
    if (state.decisionFor(AgentPermissionCategory.mcpToolCall) ==
        AgentPermissionDecision.deny) {
      return false;
    }
    final tool = _mcpToolLookup?.call(
      arguments['server_id']?.toString() ?? '',
      arguments['tool']?.toString() ?? '',
    );
    if (!_mcpNeedsApproval(state.autonomy, tool)) return true;
    final outgoing = _outgoingArguments(capability, arguments, const {});
    final scope = _egressScope(run, capability, arguments, outgoing);
    const category = AgentPermissionCategory.mcpToolCall;
    final key = '${category.jsonName}:$scope';
    var claimed = false;
    final mutation = await _runRepository
        .updateActivePermissionMetadataWithValidity(
          id: run.id,
          permissionClock: _clock,
          update: (decoded) {
            if (decoded.isMalformed) return null;
            final metadata = decoded.metadata;
            final current = AgentPermissionState.fromRunMetadata(metadata);
            if (current.decisionForScope(category, scope) !=
                AgentPermissionDecision.allow) {
              return null;
            }
            metadata[agentPermissionsMetadataKey] = AgentPermissionState(
              version: current.version,
              autonomy: current.autonomy,
              grants: current.grants,
              denials: current.denials,
              askFirst: current.askFirst,
              scopedGrants: current.scopedGrants
                  .where((item) => item != key)
                  .toSet(),
              scopedDenials: current.scopedDenials,
              pendingRequests: current.pendingRequests,
            ).toJson();
            claimed = true;
            return metadata;
          },
        );
    return claimed && mutation.applied;
  }

  bool _hasConfirmedDraft(
    Map<String, dynamic> metadata,
    String capabilityName,
    Map<String, dynamic> arguments,
  ) {
    if (!_isDraftExecution(capabilityName)) {
      return false;
    }
    final id = arguments['draft_id'];
    final token = arguments['confirmation_token'];
    if (id is! String || token is! String) return false;
    final draft = AgentExternalActionDraftState.fromRunMetadata(
      metadata,
    ).draftById(id);
    return draft != null &&
        draft.status == AgentExternalActionDraftStatus.confirmed &&
        draft.confirmationToken == token &&
        draft.operationBindingHash != null &&
        !draft.isExpiredAt(_clock());
  }

  bool _isDraftExecution(String capabilityName) =>
      capabilityName.startsWith('agent_connector_execute_') ||
      capabilityName == 'agent_browser_execute_submit_draft';

  String? _urlFetchHost(Object? rawUrl) {
    final value = rawUrl?.toString().trim();
    if (value == null || value.isEmpty || value.length > 2048) return null;
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !uri.hasScheme ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    var host = uri.host.toLowerCase();
    while (host.endsWith('.')) {
      host = host.substring(0, host.length - 1);
    }
    return sanitizeAgentPermissionScope(host);
  }

  String _egressScope(
    AgentRun run,
    AgentCapabilityDefinition capability,
    Map<String, dynamic> arguments,
    Map<String, dynamic> outgoing,
  ) {
    final binding = _canonicalJson({
      'version': 1,
      'account': _accountScope,
      'runId': run.id,
      'runSyncId': run.syncId,
      'action': capability.name,
      'destination': {
        'url': arguments['url']?.toString() ?? '',
        'account': arguments['account_id'],
        'target':
            arguments['target_id'] ??
            arguments['event_item_uuid'] ??
            arguments['item_uuid'],
        if (capability.name == 'agent_mcp_call') ...{
          'server': arguments['server_id'],
          'tool': arguments['tool'],
        },
      },
      'payload': outgoing,
    });
    return sha256.convert(utf8.encode(binding)).toString();
  }

  String _pageReadTaskScope(int runId) =>
      'page-read.${sha256.convert(utf8.encode(_canonicalJson({'account': _accountScope, 'runId': runId})))}';

  bool _isPageRead(
    AgentCapabilityDefinition capability,
    Map<String, dynamic> arguments,
  ) {
    // Closed list: a new URL tool must be reviewed before it can inherit
    // permission to read arbitrary destinations. Browser navigation changes
    // local session state, so its purity alone cannot describe this policy.
    final eligible = switch (capability.name) {
      'v2_web_extract_url' ||
      'agent_fetch_url' => capability.purity == AgentCapabilityPurity.pureRead,
      'agent_browser_open' => true,
      'agent_browser_navigate' => arguments['direction'] == null,
      'agent_browser_tabs' => arguments['action'] == 'open',
      _ => false,
    };
    return eligible &&
        _urlFetchHost(arguments['url']) != null &&
        capability.requiredPermissionCategories.contains(
          AgentPermissionCategory.urlFetch,
        ) &&
        capability.requiredPermissionCategories.every(
          (category) => const {
            AgentPermissionCategory.urlFetch,
            AgentPermissionCategory.browserInspect,
            AgentPermissionCategory.browserInteract,
          }.contains(category),
        ) &&
        capability.egress.every(
          (field) =>
              field.kind == AgentEgressKind.url && field.argument == 'url',
        ) &&
        (arguments['method'] == null || arguments['method'] == 'GET') &&
        !const [
          'body',
          'headers',
          'payload',
          'text',
          'file_id',
          'submit',
        ].any(arguments.containsKey);
  }

  Map<String, dynamic> _outgoingArguments(
    AgentCapabilityDefinition capability,
    Map<String, dynamic> arguments,
    Map<String, AgentResolvedEgressContent> resolvedContent,
  ) => {
    for (final field in capability.egress)
      field.argument: resolvedContent.containsKey(field.argument)
          ? {
              'handle': _valueAtPath(arguments, field.argument),
              'name': resolvedContent[field.argument]!.name,
              'bytes': resolvedContent[field.argument]!.bytes.length,
              'sha256': sha256
                  .convert(resolvedContent[field.argument]!.bytes)
                  .toString(),
            }
          : _valueAtPath(arguments, field.argument),
    if (capability.egress.isEmpty &&
        capability.requiredPermissionCategories.contains(
          AgentPermissionCategory.urlFetch,
        ))
      'url': arguments['url'],
  };

  Object? _valueAtPath(Map<String, dynamic> values, String path) {
    Object? descend(Object? current, List<String> segments) {
      if (segments.isEmpty) return current;
      if (current is List) {
        return current
            .map((member) => descend(member, segments))
            .toList(growable: false);
      }
      if (current is! Map) return null;
      return descend(current[segments.first], segments.skip(1).toList());
    }

    return descend(values, path.split('.'));
  }

  String _canonicalJson(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((key) => key.toString()).toList()..sort();
      return '{${keys.map((key) => '${jsonEncode(key)}:${_canonicalJson(value[key])}').join(',')}}';
    }
    if (value is List) {
      return '[${value.map(_canonicalJson).join(',')}]';
    }
    return jsonEncode(value);
  }

  Map<String, dynamic> _egressPreview(
    AgentCapabilityDefinition capability,
    Map<String, dynamic> arguments,
    Map<String, dynamic> outgoing,
    Map<String, AgentResolvedEgressContent> resolvedContent,
  ) {
    final rawPayload = _canonicalJson({
      ...outgoing,
      for (final entry in resolvedContent.entries)
        entry.key: {
          ...?outgoing[entry.key] as Map<String, dynamic>?,
          'content': _readableEgressBytes(entry.value.bytes),
        },
    });
    final payload = _canonicalJson({
      ...outgoing,
      for (final entry in resolvedContent.entries)
        entry.key: {
          ...?outgoing[entry.key] as Map<String, dynamic>?,
          'content': _readableEgressBytes(
            entry.value.bytes,
            maskBrowserPasswords:
                capability.name == 'agent_browser_execute_submit_draft',
          ),
        },
    });
    final browserText = capability.name == 'agent_browser_execute_submit_draft'
        ? _browserSubmitPreview(resolvedContent['browser_draft_id']?.bytes)
        : null;
    final bytes = utf8.encode(browserText ?? payload);
    const maxPreviewBytes = 2048;
    var previewLength = bytes.length.clamp(0, maxPreviewBytes);
    while (previewLength > 0 &&
        previewLength < bytes.length &&
        (bytes[previewLength] & 0xc0) == 0x80) {
      previewLength--;
    }
    final preview = utf8.decode(bytes.take(previewLength).toList());
    return {
      if (capability.name.startsWith('agent_ssh_'))
        'targetId': arguments['target_id'],
      'destination':
          (capability.name == 'agent_mcp_call'
              ? (_mcpServerNameLookup?.call(
                      arguments['server_id']?.toString() ?? '',
                    ) ??
                    arguments['server_id']?.toString())
              : null) ??
          arguments['target_id']?.toString() ??
          arguments['url']?.toString() ??
          (capability.name == 'agent_browser_execute_submit_draft'
              ? resolvedContent['browser_draft_id']?.name
              : null) ??
          (arguments['account_id'] == null
              ? capability.name
              : '${capability.name}, account ${arguments['account_id']}'),
      'action': capability.name == 'agent_mcp_call'
          ? arguments['tool']?.toString() ?? capability.name
          : capability.name,
      'payload': preview,
      'bytes': utf8.encode(rawPayload).length,
      'truncated': bytes.length > maxPreviewBytes,
    };
  }

  String? _browserSubmitPreview(List<int>? bytes) {
    if (bytes == null) return null;
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map ||
          decoded['fields'] is! List ||
          decoded['method'] is! String) {
        return null;
      }
      final text = StringBuffer((decoded['method'] as String).toUpperCase());
      if (decoded['enctype'] is String) text.write(' ${decoded['enctype']}');
      for (final field in decoded['fields'] as List) {
        if (field is! Map ||
            field['name'] is! String ||
            field['value'] is! String) {
          return null;
        }
        text.write('\n${jsonEncode(field['name'])} → ');
        text.write(
          jsonEncode(field['masked'] == true ? '••••' : field['value']),
        );
      }
      return text.toString();
      // log-hygiene: ignore invalid browser bytes fall back to the masked JSON preview
    } on FormatException {
      return null;
    }
  }

  String _readableEgressBytes(
    List<int> bytes, {
    bool maskBrowserPasswords = false,
  }) {
    try {
      final value = utf8.decode(bytes);
      if (!maskBrowserPasswords) return value;
      final decoded = jsonDecode(value);
      if (decoded is! Map || decoded['fields'] is! List) return value;
      for (final field in decoded['fields'] as List) {
        if (field is Map && field['masked'] == true) field['value'] = '••••';
      }
      return jsonEncode(decoded);
      // log-hygiene: ignore non-UTF8 bytes are shown as base64 in the approval preview
    } on FormatException {
      return base64Encode(bytes);
    }
  }

  Future<AgentRun> requestConfirmation({
    required AgentRun run,
    required AgentCapabilityDefinition capability,
    AgentPermissionCategory? category,
    String? scope,
  }) async {
    // Chat-tier runs are reusable for the life of a conversation and the chat
    // UI cannot surface a confirmation prompt, so a request persisted here
    // could never be answered in time yet would still be honoured days later.
    // The caller already fails the capability closed.
    if (run.runType == chatAgentRunType) return run;
    final mutation = await _runRepository
        .updateActivePermissionMetadataWithValidity(
          id: run.id,
          permissionClock: _clock,
          update: (decoded) {
            final metadata = decoded.metadata;
            final permissions = decoded.isMalformed
                ? AgentPermissionState.failClosed()
                : AgentPermissionState.fromRunMetadata(metadata);
            final requestedCategory =
                category ?? capability.requiredPermissionCategory;
            final next = permissions.requestConfirmation(
              category: requestedCategory,
              capabilityName: capability.name,
              requestedAt: _clock(),
              scope: scope,
            );
            metadata[agentPermissionsMetadataKey] = next.toJson();
            final preview = scope == null
                ? null
                : _pendingEgressPreviews['${run.id}:$scope'];
            if (preview != null) {
              metadata[egressPreviewMetadataKey] = {'scope': scope, ...preview};
            }
            return metadata;
          },
        );
    if (scope != null) _pendingEgressPreviews.remove('${run.id}:$scope');
    return mutation.run;
  }

  Future<AgentPermissionUpdateResult> allowOnceForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) {
    return _updatePermission(
      runId: runId,
      category: category,
      decision: _AgentPermissionUpdateDecision.allow,
      scope: scope,
    );
  }

  Future<AgentPermissionUpdateResult> denyForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) {
    return _updatePermission(
      runId: runId,
      category: category,
      decision: _AgentPermissionUpdateDecision.deny,
      scope: scope,
    );
  }

  Future<AgentPermissionUpdateResult> updatePermission({
    required int runId,
    required AgentPermissionCategory category,
    required AgentPermissionDecision decision,
    String? scope,
  }) {
    return switch (decision) {
      AgentPermissionDecision.allow => _updatePermission(
        runId: runId,
        category: category,
        decision: _AgentPermissionUpdateDecision.allow,
        scope: scope,
      ),
      AgentPermissionDecision.deny => _updatePermission(
        runId: runId,
        category: category,
        decision: _AgentPermissionUpdateDecision.deny,
        scope: scope,
      ),
      AgentPermissionDecision.needsConfirmation => throw ArgumentError.value(
        decision,
        'decision',
        'Permission updates only accept allow or deny.',
      ),
    };
  }

  /// Resolves the exact request displayed for an active delegated child.
  Future<AgentPermissionUpdateResult> resolveDelegatedRequest({
    required int runId,
    required int parentRunId,
    required AgentPermissionRequest request,
    required bool allow,
    bool Function()? canWrite,
  }) => _updatePermission(
    runId: runId,
    category: request.category,
    scope: request.scope,
    decision: allow
        ? _AgentPermissionUpdateDecision.allow
        : _AgentPermissionUpdateDecision.deny,
    expectedParentRunId: parentRunId,
    expectedRequest: request,
    canWrite: canWrite,
  );

  Future<AgentPermissionUpdateResult> _updatePermission({
    required int runId,
    required AgentPermissionCategory category,
    required _AgentPermissionUpdateDecision decision,
    String? scope,
    int? expectedParentRunId,
    AgentPermissionRequest? expectedRequest,
    bool Function()? canWrite,
  }) async {
    var status = AgentPermissionUpdateStatus.applied;
    var inspected = false;
    var allowedPrompt = false;
    final mutation = await _runRepository
        .updateActivePermissionMetadataWithValidity(
          id: runId,
          permissionClock: _clock,
          expectedParentRunId: expectedParentRunId,
          canWrite: canWrite,
          update: (decoded) {
            inspected = true;
            if (decoded.isMalformed) {
              status = AgentPermissionUpdateStatus.ignoredNoPendingRequest;
              return null;
            }
            final metadata = decoded.metadata;
            final state = AgentPermissionState.fromRunMetadata(metadata);
            if (expectedRequest != null) {
              final current = state.pendingFor(category, scope: scope);
              if (current == null ||
                  current.requestKey != expectedRequest.requestKey ||
                  !current.requestedAt.isAtSameMomentAs(
                    expectedRequest.requestedAt,
                  )) {
                status = AgentPermissionUpdateStatus.ignoredNoPendingRequest;
                return null;
              }
            }
            final pendingScope = scope ?? state.pendingFor(category)?.scope;
            if (decision == _AgentPermissionUpdateDecision.allow &&
                pendingScope != null &&
                RegExp(r'^[0-9a-f]{64}$').hasMatch(pendingScope)) {
              final rawPreview = metadata[egressPreviewMetadataKey];
              if (rawPreview is! Map || rawPreview['scope'] != pendingScope) {
                status = AgentPermissionUpdateStatus.ignoredNoPendingRequest;
                return null;
              }
            }
            var next = switch (decision) {
              _AgentPermissionUpdateDecision.allow => _grantIfEligible(
                state,
                category,
                pendingScope,
                (nextStatus) => status = nextStatus,
              ),
              _AgentPermissionUpdateDecision.deny => _denyIfEligible(
                state,
                category,
                pendingScope,
                (nextStatus) => status = nextStatus,
              ),
            };
            if (next == null) return null;
            allowedPrompt =
                decision == _AgentPermissionUpdateDecision.allow &&
                state.pendingFor(category, scope: pendingScope) != null;
            if (allowedPrompt) metadata['analyticsPermissionAllowed'] = true;
            final preview = metadata[egressPreviewMetadataKey];
            if (decision == _AgentPermissionUpdateDecision.allow &&
                category == AgentPermissionCategory.urlFetch &&
                state.autonomy == AgentAutonomyMode.semiAutonomous &&
                preview is Map &&
                preview['scope'] == pendingScope &&
                preview['pageRead'] == true &&
                preview['pageReadTaskScope'] == _pageReadTaskScope(runId)) {
              next = next.grantForRun(
                category,
                scope: _pageReadTaskScope(runId),
              );
            }
            metadata[agentPermissionsMetadataKey] = next.toJson();
            metadata.remove(egressPreviewMetadataKey);
            return metadata;
          },
        );
    if (!inspected) {
      status = AgentPermissionUpdateStatus.ignoredTerminalRun;
    }
    if (mutation.applied && allowedPrompt) {
      onAllowed?.call(runId);
    }
    return AgentPermissionUpdateResult(
      run: mutation.run,
      applied: mutation.applied,
      status: status,
    );
  }

  AgentPermissionState? _grantIfEligible(
    AgentPermissionState state,
    AgentPermissionCategory category,
    String? scope,
    void Function(AgentPermissionUpdateStatus status) setStatus,
  ) {
    if (scope != null && state.pendingFor(category, scope: scope) == null) {
      setStatus(AgentPermissionUpdateStatus.ignoredNoPendingRequest);
      return null;
    }
    final decision = scope == null
        ? state.decisionFor(category)
        : state.decisionForScope(category, scope);
    if (decision == AgentPermissionDecision.deny) {
      setStatus(AgentPermissionUpdateStatus.ignoredPreviouslyDenied);
      return null;
    }
    if (decision == AgentPermissionDecision.allow) {
      setStatus(AgentPermissionUpdateStatus.ignoredAlreadyAllowed);
      return null;
    }
    return state.grantForRun(category, scope: scope);
  }

  AgentPermissionState? _denyIfEligible(
    AgentPermissionState state,
    AgentPermissionCategory category,
    String? scope,
    void Function(AgentPermissionUpdateStatus status) setStatus,
  ) {
    if (scope != null && state.pendingFor(category, scope: scope) == null) {
      setStatus(AgentPermissionUpdateStatus.ignoredNoPendingRequest);
      return null;
    }
    final decision = scope == null
        ? state.decisionFor(category)
        : state.decisionForScope(category, scope);
    if (decision == AgentPermissionDecision.deny) {
      setStatus(AgentPermissionUpdateStatus.ignoredPreviouslyDenied);
      return null;
    }
    final pending = state.pendingFor(category, scope: scope) != null;
    if (!pending && decision == AgentPermissionDecision.allow) {
      setStatus(AgentPermissionUpdateStatus.ignoredAlreadyAllowed);
      return null;
    }
    return state.denyForRun(category, scope: scope);
  }
}

/// The exact outgoing content behind a handle, resolved by trusted code.
class AgentResolvedEgressContent {
  const AgentResolvedEgressContent({required this.name, required this.bytes});

  final String name;
  final List<int> bytes;
}

enum AgentPermissionUpdateStatus {
  applied,
  ignoredTerminalRun,
  ignoredNoPendingRequest,
  ignoredPreviouslyDenied,
  ignoredAlreadyAllowed,
}

/// Reports the run and outcome of a requested agent permission update.
class AgentPermissionUpdateResult {
  const AgentPermissionUpdateResult({
    required this.run,
    required this.applied,
    required this.status,
  });

  final AgentRun run;
  final bool applied;
  final AgentPermissionUpdateStatus status;
}

enum _AgentPermissionUpdateDecision { allow, deny }

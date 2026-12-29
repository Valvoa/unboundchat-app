import 'dart:convert';
import 'dart:async';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'dart:ui' show Locale, PlatformDispatcher;

import 'package:crypto/crypto.dart' show sha256;

import '../../../l10n/app_localizations.dart';

import '../../../core/database/database.dart' show AgentRun;
import '../../../core/async/bounded.dart';
import '../../../core/utils/log_ref.dart';
import '../../logging/log_events.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_fields.dart';
import '../../../core/database/tables.dart' show AgentRunStatus;
import '../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../features/agent/domain/agent_browser_recovery.dart';
import '../../../features/agent/domain/agent_browser_session.dart';
import '../../../features/agent/domain/agent_browser_tab.dart';
import '../../../features/agent/domain/agent_browser_snapshot.dart';
import '../../../features/agent/domain/agent_capability.dart';
import '../../../features/agent/domain/agent_external_action_draft.dart';
import '../../../features/agent/domain/agent_permission.dart';
import '../agent_permission_service.dart';
import '../agent_json_schema_validator.dart';
import '../runtime/web/web_extractor.dart' show WebExtractor, sameWebUrl;
import '../runtime/web/web_page_failure.dart';
import 'agent_browser_session_service.dart';
import 'android_browser_action_channel.dart';
import 'browser_startup_diagnostics.dart';
import 'browser_upload_transport.dart';
import '../../../core/errors/exceptions.dart';
import '../../../features/workspace/domain/workspace_file_store.dart';
import '../runtime/tools/browser/browser_observed_projection.dart';
import '../runtime/tool_schemas/browser_tool_schemas.dart';

part '../runtime/tools/browser/browser_kernel_reads.dart';
part 'agent_browser_v2_failures.dart';
part 'agent_browser_session_open.dart';

const browserV2ToolNames = <String>[
  'agent_browser_upload',
  'agent_browser_tabs',
  'agent_browser_open',
  'agent_browser_snapshot',
  'agent_browser_click',
  'agent_browser_type',
  'agent_browser_press',
  'agent_browser_select',
  'agent_browser_check',
  'agent_browser_scroll',
  'agent_browser_navigate',
  'agent_browser_wait',
  'agent_browser_extract',
  'agent_browser_screenshot',
  'agent_browser_get_images',
  'agent_browser_console',
  'agent_browser_dialog',
  'agent_browser_dialog_inspect',
  'agent_browser_close',
  'agent_browser_search',
  'agent_browser_find',
  'agent_browser_dropdown_options',
];

/// One executor per tool keeps the model contract explicit while sharing the
/// same guarded page state and external-action draft path.
class AgentBrowserV2Capability implements AgentCapabilityExecutor {
  const AgentBrowserV2Capability(
    this.name,
    this._browser,
    this._runs,
    this._permissions, {
    this.uploadFileReader,
  });

  final BrowserUploadFileReader? uploadFileReader;
  final String name;
  final AgentBrowserSessionService _browser;
  final AgentRunRepository _runs;
  final AgentPermissionService _permissions;

  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: name,
    description: _description(name),
    parameters: _parameters(name),
    requiredPermissionCategory: switch (name) {
      'agent_browser_dialog_inspect' ||
      'agent_browser_open' ||
      'agent_browser_search' ||
      'agent_browser_find' ||
      'agent_browser_dropdown_options' ||
      'agent_browser_snapshot' ||
      'agent_browser_wait' ||
      'agent_browser_extract' ||
      'agent_browser_screenshot' ||
      'agent_browser_get_images' ||
      'agent_browser_console' ||
      'agent_browser_close' => AgentPermissionCategory.browserInspect,
      _ => AgentPermissionCategory.browserInteract,
    },
    requiredPermissionCategories: switch (name) {
      'agent_browser_upload' => const [
        AgentPermissionCategory.browserInteract,
        AgentPermissionCategory.workspaceContentRead,
        AgentPermissionCategory.browserSubmit,
      ],
      'agent_browser_open' => const [
        AgentPermissionCategory.browserInspect,
        AgentPermissionCategory.urlFetch,
      ],
      'agent_browser_navigate' || 'agent_browser_tabs' => const [
        AgentPermissionCategory.browserInteract,
        AgentPermissionCategory.urlFetch,
      ],
      _ => null,
    },
    purity: switch (name) {
      'agent_browser_dialog_inspect' ||
      'agent_browser_search' ||
      'agent_browser_find' ||
      'agent_browser_dropdown_options' ||
      'agent_browser_snapshot' ||
      'agent_browser_wait' ||
      'agent_browser_extract' ||
      'agent_browser_screenshot' => AgentCapabilityPurity.pureRead,
      'agent_browser_get_images' ||
      'agent_browser_console' => AgentCapabilityPurity.pureRead,
      _ => AgentCapabilityPurity.sideEffecting,
    },
    costClass: AgentCapabilityCostClass.expensive,
    // An upload path stays local. Its binary disclosure is admitted by the
    // exact user draft at the upload sink, not a string/handle egress field.
    egress: switch (name) {
      'agent_browser_open' ||
      'agent_browser_navigate' ||
      'agent_browser_tabs' => const [
        AgentEgressField(argument: 'url', kind: AgentEgressKind.url),
      ],
      'agent_browser_type' => const [
        AgentEgressField(argument: 'text', kind: AgentEgressKind.browserInput),
      ],
      'agent_browser_select' => const [
        AgentEgressField(
          argument: 'values_or_labels',
          kind: AgentEgressKind.browserInput,
        ),
      ],
      'agent_browser_dialog' => const [
        AgentEgressField(
          argument: 'prompt_text',
          kind: AgentEgressKind.browserInput,
        ),
      ],
      _ => const [],
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    call = normalizeAgentCapabilityCall(
      call,
      definition.parameters,
      anyEmptyOptional: true,
    );
    final argumentProblems = validateAgentArguments(
      definition.parameters,
      call.arguments,
    );
    if (argumentProblems.isNotEmpty) {
      return _argumentFailure('browser_invalid_request', argumentProblems);
    }
    final refProblems = browserRefArgumentProblems(call.arguments);
    if (refProblems.isNotEmpty) {
      return _argumentFailure('browser_invalid_payload', refProblems);
    }
    try {
      final result = switch (name) {
        'agent_browser_upload' => await _upload(call),
        'agent_browser_tabs' => await _tabs(call),
        'agent_browser_open' => await _open(call),
        'agent_browser_snapshot' => await _snapshot(call),
        'agent_browser_search' ||
        'agent_browser_find' ||
        'agent_browser_dropdown_options' => await _structuredRead(call),
        'agent_browser_click' ||
        'agent_browser_type' ||
        'agent_browser_press' ||
        'agent_browser_select' ||
        'agent_browser_check' ||
        'agent_browser_scroll' => await _action(call),
        'agent_browser_navigate' => await _navigate(call),
        'agent_browser_wait' => await _wait(call),
        'agent_browser_extract' => await _extract(call),
        'agent_browser_screenshot' => await _screenshot(call),
        'agent_browser_get_images' => await _getImages(call),
        'agent_browser_console' => await _console(call),
        'agent_browser_dialog' ||
        'agent_browser_dialog_inspect' => await _dialog(call),
        'agent_browser_close' => await _close(call),
        _ => _failure('invalid_browser_tool'),
      };
      return _withDownloads(result, call);
      // log-hygiene: ignore The user hand-back is returned with a fresh page snapshot.
    } on BrowserTakeoverResumedException catch (resumed) {
      final snapshot = await _browser.snapshot(
        runId: call.run.id,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
        sessionId: resumed.sessionId,
      );
      return _withDownloads(
        _snapshotResult(snapshot, status: 'user_took_over', action: 'snapshot'),
        call,
      );
      // log-hygiene: ignore The tool returns this error code to the model.
      // log-hygiene: ignore Tab refusals return a fixed tool error code.
    } on BrowserTabException catch (error) {
      call.throwIfCancelled();
      return _failure(switch (error.fault) {
        BrowserTabFault.limit => 'tab_limit',
        BrowserTabFault.unknownTab => 'tab_unknown',
        BrowserTabFault.wrongOwner => 'tab_wrong_owner',
        BrowserTabFault.staleReference => 'tab_stale_reference',
        BrowserTabFault.inactiveTab => 'tab_inactive',
        BrowserTabFault.dialogPending => 'dialog_pending',
        BrowserTabFault.staleDialog => 'tab_stale_dialog',
        BrowserTabFault.permitMismatch => 'tab_permit_mismatch',
        BrowserTabFault.retired => 'browser_session_closed',
        BrowserTabFault.bufferLimit => 'tab_buffer_limit',
        BrowserTabFault.nativeChildUnsupported ||
        BrowserTabFault.childSetupUnavailable => 'popup_unsupported',
        BrowserTabFault.blockedUrl => 'blocked_url_host',
      });
      // log-hygiene: ignore The tool returns this fixed error code to its caller.
    } on BrowserUploadException catch (error) {
      return _failure(error.errorCode);
      // log-hygiene: ignore Workspace read refusals are returned to the tool.
    } on WorkspaceException catch (error) {
      return _failure(error.errorCode);
      // log-hygiene: ignore AndroidBrowserActionChannel reports native refusal codes before propagation.
    } on BrowserNativeException catch (error) {
      // The channel owns the structured event; the kernel classifies this code.
      return _failure(
        error.errorCode,
        facts: {
          'error_code': error.errorCode,
          'recovery_hint': error.recoveryHint,
        },
      );
      // log-hygiene: ignore The tool returns this fixed error code to its caller.
    } on BrowserSessionException catch (error) {
      return _failure(
        error.errorType,
        timedOut: error.status == BrowserNavigationStatus.timedOut,
      );
      // log-hygiene: ignore The tool returns browser_invalid_payload to the model.
    } on FormatException catch (error) {
      return _argumentFailure('browser_invalid_payload', [
        _browserParseProblem(error),
      ]);

      // log-hygiene: ignore The tool returns browser_invalid_request to the model.
    } on ArgumentError {
      return _argumentFailure('browser_invalid_request', const [
        'arguments: invalid browser action; use the declared fields and a fresh snapshot',
      ]);
    }
  }

  Future<AgentCapabilityResult> _withDownloads(
    AgentCapabilityResult result,
    AgentCapabilityCall call,
  ) async {
    final additions = <String, dynamic>{};
    try {
      final files = await _browser.collectDownloadedFiles(
        call.run.id,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
      );
      if (files.isEmpty) return result;
      additions['downloaded_files'] = files
          .map((file) => file.toJson())
          .toList();
    } catch (error) {
      call.throwIfCancelled();
      if (error is AgentCapabilityCancelledException ||
          error is BrowserSessionException &&
              error.status == BrowserNavigationStatus.cancelled) {
        rethrow;
      }
      final timedOut =
          error is TimeoutException ||
          error is BrowserSessionException &&
              error.status == BrowserNavigationStatus.timedOut;
      final code = error is LoggableError
          ? error.errorCode
          : AppErrorCode.boundedOperationFailed;
      AppLogger.instance.event(
        timedOut
            ? LogEvents.agentBrowserObservationTimedOut
            : LogEvents.agentBrowserObservationDegraded,
        fields: {
          'runRef': LogValue.ref(LogRef.rowId(call.run.id)),
          'stage': LogValue.token('download_import'),
          'failureType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(code),
        },
      );
      // The action already settled. A receipt import cannot grant replay or
      // replace its success, uncertainty, or private guard evidence.
      additions['download_error'] = {'error_code': code, 'timed_out': timedOut};
    }
    final data = {...result.data, ...additions};
    if (result is BrowserGuardedCapabilityResult) {
      return BrowserGuardedCapabilityResult(
        data: data,
        targetIdentities: result.targetIdentities,
        interactiveNodeCount: result.interactiveNodeCount,
      );
    }
    return AgentCapabilityResult(
      data: data,
      error: result.error,
      imageAttachments: result.imageAttachments,
      admissionFailure: result.admissionFailure,
      faultCode: result.faultCode,
      faultStage: result.faultStage,
      errorCause: result.errorCause,
      errorOrigin: result.errorOrigin,
      policyDenied: result.policyDenied,
      unknownEffect: result.unknownEffect,
      attempt: result.attempt,
    );
  }

  Future<AgentCapabilityResult> _snapshot(AgentCapabilityCall call) async {
    final id = _sessionId(call);
    if (id == null) return _failure('invalid_session_id');
    final snap = await _browser.snapshot(
      runId: call.run.id,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
      sessionId: id,
      scopeRef: _string(call.arguments['scope_ref'], 120),
      interactiveOnly: call.arguments['interactive_only'] == true,
      maxChars: _integer(call.arguments['max_chars'], 12000, 200, 50000),
      offset: _integer(call.arguments['offset'], 0, 0, 3000),
      continuation: call.arguments['continuation'] is Map
          ? (call.arguments['continuation'] as Map).cast<String, Object?>()
          : null,
      sinceRev: _nullableInteger(call.arguments['since_rev'], 0, 1 << 31),
    );
    return _snapshotResult(
      snap,
      status: 'snapshot',
      action: 'snapshot',
      includeStateDigest:
          call.arguments['continuation'] == null &&
          !snap.isContinuation &&
          !snap.scanChunk &&
          call.arguments['scope_ref'] == null &&
          call.arguments['interactive_only'] != true &&
          (call.arguments['offset'] == null || call.arguments['offset'] == 0) &&
          snap.offset == 0 &&
          call.arguments['since_rev'] == null,
    );
  }

  Future<AgentCapabilityResult> _action(AgentCapabilityCall call) async {
    final id = _sessionId(call);
    if (id == null) return _failure('invalid_session_id');
    if (_browser.pageActionsAvailable(id) == false) {
      return _failure(
        _browser.pageActionsUnavailableReason(id) ??
            'browser_page_bridge_unavailable',
      );
    }
    var ref = _string(call.arguments['ref'], 120);
    final action = switch (name) {
      'agent_browser_click' => 'click',
      'agent_browser_type' => 'type',
      'agent_browser_press' => 'press',
      'agent_browser_select' => 'select',
      'agent_browser_check' => 'check',
      'agent_browser_scroll' => 'scroll',
      _ => '',
    };
    if (ref == null &&
        action != 'press' &&
        action != 'scroll' &&
        !(action == 'click' &&
            call.arguments['x'] is num &&
            call.arguments['y'] is num)) {
      return _argumentFailure('invalid_ref', const [
        'ref: must be a ref from the latest snapshot (e.g. "e12")',
      ]);
    }
    final snap = await _browser.snapshot(
      runId: call.run.id,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
      sessionId: id,
      // Compare the same full-page facts before and after the action. Text
      // budgets change only the rendered text, which the digest excludes.
      maxChars: 2000,
    );
    // Freeze tab identity/count before input: the engine's current metadata
    // advances when a popup is admitted, even if the parent content is stable.
    final preStateDigest = _browserStateDigest(snap);
    if (ref == null && action == 'click') {
      final resolved = await _browser.coordinateTarget(
        runId: call.run.id,
        sessionId: id,
        doc: snap.doc,
        x: (call.arguments['x'] as num).toDouble(),
        y: (call.arguments['y'] as num).toDouble(),
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
      );
      if (resolved['code'] != 'OK') {
        return _failure(
          'manual_target_required',
          code: resolved['code'] as String? ?? 'NEEDS_USER',
        );
      }
      ref = resolved['ref'] as String?;
      if (ref == null) {
        return _argumentFailure('invalid_ref', const [
          'ref: must be a ref from the latest snapshot (e.g. "e12")',
        ]);
      }
    }
    final node = ref == null ? null : _node(snap, ref);
    // Reading structural nodes must not widen the set of input targets. A
    // retained scroll root permits movement only, never a click or typed input.
    final scrollRoot =
        action == 'scroll' &&
        (snap.scrollRoots.contains(ref) ||
            call.arguments['mode'] == 'element' ||
            call.arguments['mode'] == 'text');
    if (ref != null && (node == null || !node.actionable && !scrollRoot)) {
      return _failure('stale_ref', code: 'STALE_REF');
    }
    if (action == 'type') {
      final content = _string(call.arguments['text'], 1000, allowEmpty: true);
      if (content == null) {
        return _argumentFailure('invalid_text', const [
          'text: must be a string of at most 1000 characters',
        ]);
      }
      if (node?.sensitive != null && node?.sensitive != 'personal') {
        return _failure('manual_input_required', code: 'NEEDS_USER');
      }
    }
    if (action == 'scroll' &&
        (['container', 'element'].contains(call.arguments['mode']) &&
                ref == null ||
            call.arguments['mode'] == 'container' &&
                !snap.scrollRoots.contains(ref))) {
      return _argumentFailure('browser_invalid_request', const [
        'ref: must identify the observed scroll container or element',
      ]);
    }
    if (action == 'check' && call.arguments['checked'] is! bool) {
      return _argumentFailure('browser_invalid_request', const [
        'checked: must be a boolean',
      ]);
    }
    final request = BrowserActionRequest(
      doc: snap.doc,
      ref: ref,
      action: action,
      expectName: _string(call.arguments['expect_name'], 200),
      text: action == 'type' ? call.arguments['text'] as String? : null,
      key: action == 'press' ? _string(call.arguments['key'], 30) : null,
      values: action == 'select'
          ? _strings(call.arguments['values_or_labels'], 50)
          : null,
      checked: action == 'check' ? call.arguments['checked'] as bool? : null,
      scrollMode: action == 'scroll'
          ? _string(call.arguments['mode'], 12)
          : null,
      scrollText: action == 'scroll'
          ? _string(call.arguments['text'], 1000)
          : null,
      direction: action == 'scroll'
          ? _string(call.arguments['direction'], 10)
          : null,
      amount: action == 'scroll'
          ? _integer(call.arguments['amount'], 600, 1, 5000)
          : null,
      clear: call.arguments['clear'] == true,
      submit: call.arguments['submit'] == true,
    );
    if (action == 'check' && request.checked == null ||
        action == 'press' && request.key == null ||
        action == 'select' &&
            (request.values == null || request.values!.isEmpty) ||
        action == 'scroll' &&
            !['element', 'text'].contains(request.scrollMode) &&
            !['up', 'down', 'left', 'right'].contains(request.direction)) {
      return _argumentFailure('browser_invalid_request', [
        switch (action) {
          'check' => 'checked: must be a boolean',
          'press' => 'key: must be a supported non-empty key name',
          'select' =>
            'values_or_labels: must contain 1 to 50 strings of at most 200 characters',
          _ =>
            'direction: must be up, down, left or right for page/container scrolling',
        },
      ]);
    }
    if (action == 'type' &&
        request.submit &&
        _string(call.arguments['draft_id'], 120) != null &&
        _string(call.arguments['confirmation_token'], 120) != null) {
      final enter = BrowserActionRequest(
        doc: snap.doc,
        ref: ref,
        action: 'press',
        key: 'Enter',
      );
      final effect = await _browser.classifyEffect(
        runId: call.run.id,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
        sessionId: id,
        ref: ref!,
        action: 'press',
        key: 'Enter',
      );
      if (effect.effect != 'transmit' && effect.risk != 'payment') {
        return _failure('browser_submit_payload_changed');
      }
      final gate = await _confirmOrDraft(
        call,
        id: id,
        request: enter,
        classification: effect,
      );
      if (gate != null) return gate;
      final approved = effect.effect == 'transmit' && effect.method == 'post'
          ? enter.withApproval(_approvedPayload(effect))
          : enter;
      final outcome = await _browser.act(
        runId: call.run.id,
        sessionId: id,
        request: approved,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
      );
      final actionFacts = {
        ..._browser.tabMetadata(id),
        if (outcome is BrowserTabActionOutcome) ...outcome.tabReceipts,
      };
      if (!outcome.ok) {
        return _failure(
          _outcomeError(outcome.code),
          code: outcome.code.wireName,
          detail: outcome.detail,
          facts: {...actionFacts, ..._refusalPageFacts(outcome, snap)},
        );
      }
      final completed = await _runs.markExternalActionDraftExecuted(
        runId: call.run.id,
        draftId: _string(call.arguments['draft_id'], 120)!,
        confirmationToken: _string(call.arguments['confirmation_token'], 120)!,
        actionType: effect.risk == 'payment'
            ? AgentExternalActionType.paymentSubmit
            : AgentExternalActionType.browserSubmit,
        provider: 'browser',
        requiredOperationBindingHash: browserActionOperationBinding(
          id,
          enter,
          effect,
          tabId: _browser.tabMetadata(id)['active_tab_id'],
        ),
      );
      if (!completed.applied) {
        return _failure('browser_audit_persistence_failed');
      }
      final after = await _browser.snapshot(
        runId: call.run.id,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
        sessionId: id,
        maxChars: 5000,
      );
      final recovery = _recoveryResult(
        after,
        receipts: _tabActionReceipts(actionFacts),
      );
      if (recovery != null) return recovery;
      return _guardedResult(after, {
        ..._browser.tabMetadata(after.sessionId),
        ..._tabActionReceipts(actionFacts),
        'status': 'acted',
        'action_name': 'press',
        'action_type': 'press',
        'outcome': outcome.toToolJson(),
        'targets_changed': _browserTargetsChanged(snap, after),
        'progressed': _browserActionProgressed(snap, after),
        ...after.toToolJson(),
        if (node != null)
          'action_target_digest': _browserTargetIdentity(node, after.sessionId),
        'page_url_digest': _browserUrlDigest(after.url, after.sessionId),
        'pre_state_digest': preStateDigest,
        'state_digest': _browserStateDigest(after),
        'host': after.url.host,
        'path': after.url.path,
      });
    }
    final transmitAction =
        action == 'click' || action == 'press' && request.key == 'Enter';
    BrowserEffectClassification? transmitEffect;
    var effectiveRequest = request;
    if (transmitAction) {
      final classified = await _browser.classifyEffect(
        runId: call.run.id,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
        sessionId: id,
        ref: ref ?? '',
        action: action,
        key: request.key,
      );
      if (classified.effect == 'transmit' || classified.risk == 'payment') {
        transmitEffect = classified;
        final draft = await _confirmOrDraft(
          call,
          id: id,
          request: request,
          classification: classified,
        );
        if (draft != null) return draft;
        if (classified.effect == 'transmit' && classified.method == 'post') {
          effectiveRequest = request.withApproval(_approvedPayload(classified));
        }
      }
    }
    final outcome = await _browser.act(
      runId: call.run.id,
      sessionId: id,
      request: effectiveRequest,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
    );
    var actionFacts = {
      ..._browser.tabMetadata(id),
      if (outcome is BrowserTabActionOutcome) ...outcome.tabReceipts,
    };
    if (!outcome.ok) {
      return _failure(
        _outcomeError(outcome.code),
        code: outcome.code.wireName,
        detail: outcome.detail,
        timedOut: outcome.code == BrowserActionCode.timeout,
        facts: {...actionFacts, ..._refusalPageFacts(outcome, snap)},
      );
    }
    if (transmitEffect != null) {
      final draftId = _string(call.arguments['draft_id'], 120);
      final token = _string(call.arguments['confirmation_token'], 120);
      if (draftId != null && token != null) {
        final completed = await _runs.markExternalActionDraftExecuted(
          runId: call.run.id,
          draftId: draftId,
          confirmationToken: token,
          actionType: transmitEffect.risk == 'payment'
              ? AgentExternalActionType.paymentSubmit
              : AgentExternalActionType.browserSubmit,
          provider: 'browser',
          requiredOperationBindingHash: browserActionOperationBinding(
            id,
            request,
            transmitEffect,
            tabId: _browser.tabMetadata(id)['active_tab_id'],
          ),
        );
        if (!completed.applied) {
          return _failure('browser_audit_persistence_failed');
        }
      }
    }
    if (action == 'type' && request.submit) {
      final enter = BrowserActionRequest(
        doc: snap.doc,
        ref: ref,
        action: 'press',
        key: 'Enter',
      );
      final effect = await _browser.classifyEffect(
        runId: call.run.id,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
        sessionId: id,
        ref: ref!,
        action: 'press',
        key: 'Enter',
      );
      if (effect.effect == 'transmit' || effect.risk == 'payment') {
        final draft = await _confirmOrDraft(
          call,
          id: id,
          request: enter,
          classification: effect,
        );
        if (draft != null) return draft;
      }
      final approvedEnter =
          effect.effect == 'transmit' && effect.method == 'post'
          ? enter.withApproval(_approvedPayload(effect))
          : enter;
      final enterOutcome = await _browser.act(
        runId: call.run.id,
        sessionId: id,
        request: approvedEnter,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
      );
      final enterFacts = {
        ..._browser.tabMetadata(id),
        if (enterOutcome is BrowserTabActionOutcome)
          ...enterOutcome.tabReceipts,
      };
      actionFacts = {
        ...actionFacts,
        ...enterFacts,
        'new_tab_ids': {
          ...?actionFacts['new_tab_ids'] as List?,
          ...?enterFacts['new_tab_ids'] as List?,
        }.toList(),
      };
      if (!enterOutcome.ok) {
        return _failure(
          _outcomeError(enterOutcome.code),
          code: enterOutcome.code.wireName,
          detail: enterOutcome.detail,
          facts: {...actionFacts, ..._refusalPageFacts(enterOutcome, snap)},
        );
      }
    }
    final after = await _browser.snapshot(
      runId: call.run.id,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
      sessionId: id,
      maxChars: 5000,
    );
    final recovery = _recoveryResult(
      after,
      receipts: _tabActionReceipts(actionFacts),
    );
    if (recovery != null) return recovery;
    return _guardedResult(after, {
      ..._browser.tabMetadata(after.sessionId),
      ..._tabActionReceipts(actionFacts),
      'status': 'acted',
      'action_name': action,
      'action_type': action,
      'outcome': outcome.toToolJson(),
      'targets_changed': _browserTargetsChanged(snap, after),
      'progressed': _browserActionProgressed(snap, after),
      ...after.toToolJson(),
      if (node != null)
        'action_target_digest': _browserTargetIdentity(node, after.sessionId),
      'page_url_digest': _browserUrlDigest(after.url, after.sessionId),
      'pre_state_digest': preStateDigest,
      'state_digest': _browserStateDigest(after),
      'host': after.url.host,
      'path': after.url.path,
    });
  }

  Future<AgentCapabilityResult?> _confirmOrDraft(
    AgentCapabilityCall call, {
    required String id,
    required BrowserActionRequest request,
    required BrowserEffectClassification classification,
  }) async {
    final latestRun = await _runs.getRun(call.run.id);
    final submitDefinition = AgentCapabilityDefinition(
      name: name,
      description: definition.description,
      parameters: const {'type': 'object', 'properties': {}},
      requiredPermissionCategory: AgentPermissionCategory.browserSubmit,
      purity: AgentCapabilityPurity.sideEffecting,
      costClass: AgentCapabilityCostClass.expensive,
    );
    final permission = _permissions.check(
      run: latestRun,
      capability: submitDefinition,
    );
    if (permission.needsConfirmation) {
      await _permissions.requestConfirmation(
        run: latestRun,
        capability: submitDefinition,
        category: AgentPermissionCategory.browserSubmit,
      );
      return _failure('browser_submit_permission_required');
    }
    if (permission.isDenied) {
      return _failure('browser_submit_permission_denied');
    }
    final actionType = classification.risk == 'payment'
        ? AgentExternalActionType.paymentSubmit
        : AgentExternalActionType.browserSubmit;
    final risk = classification.risk == 'payment'
        ? AgentExternalActionRiskLevel.critical
        : AgentExternalActionRiskLevel.high;
    final expected = browserActionOperationBinding(
      id,
      request,
      classification,
      tabId: _browser.tabMetadata(id)['active_tab_id'],
    );
    final draftId = _string(call.arguments['draft_id'], 120);
    final token = _string(call.arguments['confirmation_token'], 120);
    if (draftId == null || token == null) {
      final draft = await _runs.createExternalActionDraft(
        runId: call.run.id,
        provider: 'browser',
        actionType: actionType,
        targetSummary: '${classification.name} on ${classification.host}',
        riskLevel: risk,
        sanitizedPayloadSummary:
            '${classification.method.toUpperCase()} to '
            '${classification.host}; ${classification.fields.length} fields; '
            '${classification.fields.where((f) => f.containsKey('sensitive')).length} masked.',
        expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 5)),
        context: {
          'session_id': id,
          'host': classification.host,
          'method': classification.method,
          'risk': classification.risk,
        },
        operationBindingHash: expected,
      );
      return AgentCapabilityResult.ok({
        'status': 'pending_confirmation',
        'draft_id': draft.id,
        'confirmation_token': draft.confirmationToken,
        'provider': 'browser',
        'action_type': actionType.jsonName,
        'risk_level': risk.jsonName,
        'host': classification.host,
        'method': classification.method,
        'control_name': classification.name,
        'fields': classification.fields,
        'operation_binding_hash': expected,
        'expires_in_seconds': 300,
      });
    }
    final fresh = await _browser.classifyEffect(
      runId: call.run.id,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
      sessionId: id,
      ref: request.ref ?? '',
      action: request.action,
      key: request.key,
    );
    if (browserActionOperationBinding(
          id,
          request,
          fresh,
          tabId: _browser.tabMetadata(id)['active_tab_id'],
        ) !=
        expected) {
      return _failure('browser_submit_payload_changed');
    }
    final started = await _runs.markExternalActionDraftExecuting(
      runId: call.run.id,
      draftId: draftId,
      confirmationToken: token,
      actionType: actionType,
      provider: 'browser',
      requiredOperationBindingHash: expected,
    );
    if (!started.applied) {
      return _failure(
        started.status ==
                AgentExternalActionDraftMutationStatus.operationBindingMismatch
            ? 'browser_submit_payload_changed'
            : 'invalid_confirmation',
      );
    }
    final justBeforeSink = await _browser.classifyEffect(
      runId: call.run.id,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
      sessionId: id,
      ref: request.ref ?? '',
      action: request.action,
      key: request.key,
    );
    if (browserActionOperationBinding(
          id,
          request,
          justBeforeSink,
          tabId: _browser.tabMetadata(id)['active_tab_id'],
        ) !=
        expected) {
      return _failure('browser_submit_payload_changed');
    }
    return null;
  }

  Future<AgentCapabilityResult> _navigate(AgentCapabilityCall call) async {
    final id = _sessionId(call);
    if (id == null) return _failure('invalid_session_id');
    final url = _string(call.arguments['url'], 2048);
    final direction = _string(call.arguments['direction'], 12);
    if (url != null && direction != null ||
        direction != null &&
            !['back', 'forward', 'reload'].contains(direction)) {
      return _argumentFailure('browser_invalid_request', const [
        'url/direction: use a URL or back, forward, reload; not both',
      ]);
    }
    final result = switch (direction) {
      'back' => await _browser.goBack(
        runId: call.run.id,
        sessionId: id,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
      ),
      'forward' => await _browser.goForward(
        runId: call.run.id,
        sessionId: id,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
      ),
      'reload' => await _browser.reload(
        runId: call.run.id,
        sessionId: id,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
      ),
      _ when url != null => await _browser.openUrl(
        runId: call.run.id,
        sessionId: id,
        url: url,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
      ),
      _ => null,
    };
    if (result == null) {
      return _argumentFailure('browser_invalid_request', const [
        'url/direction: provide a URL or back, forward, reload',
      ]);
    }
    if (!result.isSuccess) {
      return _failure(
        result.errorType ?? 'browser_navigation_failed',
        timedOut: result.timedOut,
        navigation: result,
        requestedUrl: url,
      );
    }
    final snap = await _browser.snapshot(
      runId: call.run.id,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
      sessionId: id,
    );
    return _snapshotResult(
      snap,
      status: 'navigated',
      action: direction ?? 'url',
      requestedUrl: url,
    );
  }

  Future<AgentCapabilityResult> _wait(AgentCapabilityCall call) async {
    final id = _sessionId(call);
    if (id == null) return _failure('invalid_session_id');
    final text = _string(call.arguments['text'], 500);
    final goneRef = _string(call.arguments['ref_gone'], 120);
    final urlContains = _string(call.arguments['url_contains'], 500);
    if (text == null && goneRef == null && urlContains == null) {
      return _argumentFailure('browser_invalid_request', const [
        'text/ref_gone/url_contains: provide at least one wait condition',
      ]);
    }
    final result = await _browser.waitFor(
      runId: call.run.id,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
      sessionId: id,
      text: text,
      goneRef: goneRef,
      urlContains: urlContains,
      timeoutMs: _integer(call.arguments['timeout_ms'], 5000, 1, 15000),
    );
    return AgentCapabilityResult.ok({
      'status': result['ok'] == true ? 'ready' : 'unknown',
      'code': result['code'] ?? 'INVALID',
      'session_id': id,
    });
  }

  Future<AgentCapabilityResult> _extract(AgentCapabilityCall call) async {
    final id = _sessionId(call);
    if (id == null) return _failure('invalid_session_id');
    if (_browser.featureFacts(id)['structured_reads'] == true ||
        call.arguments.containsKey('continuation') ||
        call.arguments.containsKey('output_schema') ||
        call.arguments.containsKey('already_collected')) {
      return _structuredRead(call);
    }
    final result = await _browser.extract(
      runId: call.run.id,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
      sessionId: id,
      scopeRef: _string(call.arguments['scope_ref'], 120),
      maxChars: _integer(call.arguments['max_chars'], 20000, 200, 100000),
    );
    final rawUrl = result['url'];
    final finalUrl = rawUrl is String ? WebExtractor.resultUrl(rawUrl) : null;
    final text = result['text'];
    final pageFailure = text is String
        ? webPageFailure(
            text: text,
            headings: text
                .split('\n')
                .where((line) => line.startsWith('# '))
                .map((line) => line.substring(2)),
            truncated:
                result['truncated'] == true ||
                call.arguments['scope_ref'] != null,
          )
        : null;
    return AgentCapabilityResult(
      data: {
        'status': 'extracted',
        'session_id': id,
        'final_url': ?finalUrl,
        if (pageFailure != null) ...{
          'page_status': 'error_page',
          'error_type': pageFailure,
          'stage': 'page',
          'recovery':
              'Use the site search or links, or another source; this error page verifies no facts.',
        },
        'text': result['text'],
        'truncated': result['truncated'],
        'incomplete': result['incomplete'] == true,
      },
    );
  }

  Future<AgentCapabilityResult> _screenshot(AgentCapabilityCall call) async {
    final id = _sessionId(call);
    if (id == null) return _failure('invalid_session_id');
    final annotated = call.arguments['annotate'] == true
        ? await _browser.annotatedScreenshot(
            runId: call.run.id,
            isCancelled: call.isCancelled,
            cancellationSignal: call.cancellationSignal,
            sessionId: id,
          )
        : null;
    final image =
        annotated?.image ??
        (call.arguments['annotate'] == true
            ? null
            : await _browser.screenshotBytes(
                runId: call.run.id,
                isCancelled: call.isCancelled,
                cancellationSignal: call.cancellationSignal,
                sessionId: id,
              ));
    if (image == null) return _failure('browser_screenshot_unavailable');
    return AgentCapabilityResult.ok(
      {
        'status': 'captured',
        'session_id': id,
        'mime_type': image.mimeType,
        'byte_count': image.bytes.length,
        'viewport': image.viewport.toJson(),
        if (annotated != null)
          'annotations': [
            for (var i = 0; i < annotated.refs.length; i++)
              {'number': i + 1, 'ref': annotated.refs[i]},
          ],
      },
      imageAttachments: [
        AgentCapabilityImageAttachment(
          base64Data: base64Encode(image.bytes),
          mimeType: image.mimeType,
          fileName: 'browser-screenshot.jpg',
        ),
      ],
    );
  }

  Future<AgentCapabilityResult> _getImages(AgentCapabilityCall call) async {
    final id = _sessionId(call);
    if (id == null) return _failure('invalid_session_id');
    final images = await _browser.getImages(
      runId: call.run.id,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
      sessionId: id,
    );
    return AgentCapabilityResult.ok({
      'status': 'listed',
      'session_id': id,
      'images': images,
      'count': images.length,
    });
  }

  Future<AgentCapabilityResult> _console(AgentCapabilityCall call) async {
    final id = _sessionId(call);
    if (id == null) return _failure('invalid_session_id');
    if (call.arguments.containsKey('expression')) {
      return _failure('browser_console_expression_unsupported');
    }
    final result = await _browser.console(
      runId: call.run.id,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
      sessionId: id,
      clear: call.arguments['clear'] == true,
    );
    return AgentCapabilityResult.ok({
      'status': 'captured',
      'session_id': id,
      ...result,
    });
  }

  Future<AgentCapabilityResult> _dialog(AgentCapabilityCall call) async {
    final id = _sessionId(call);
    if (id == null) return _failure('invalid_session_id');
    final pending = await _browser.pendingDialog(
      runId: call.run.id,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
      sessionId: id,
      tabId: _string(call.arguments['tab_id'], 128),
    );
    if (pending['pending'] != true) {
      return _failure('browser_dialog_not_pending');
    }
    if (name == 'agent_browser_dialog_inspect' ||
        !call.arguments.containsKey('accept')) {
      return AgentCapabilityResult.ok({
        'status': 'dialog_pending',
        'session_id': id,
        ...pending,
      });
    }
    for (final key in ['dialog_id', 'page_id', 'tab_id']) {
      if (call.arguments[key] == null || call.arguments[key] != pending[key]) {
        return _failure('browser_dialog_changed');
      }
    }
    final accepted = await _browser.answerDialog(
      runId: call.run.id,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
      sessionId: id,
      accept: call.arguments['accept'] == true,
      tabId: call.arguments['tab_id'] as String?,
      pageId: call.arguments['page_id'] as String?,
      dialogId: call.arguments['dialog_id'] as String?,
      promptText: _string(call.arguments['prompt_text'], 1000),
    );
    return AgentCapabilityResult.ok({
      'status': accepted ? 'answered' : 'unknown',
      'session_id': id,
      'dialog_type': pending['type'],
    });
  }

  Future<AgentCapabilityResult> _close(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final id = _sessionId(call);
    final rawOwner = call.arguments['owning_run_id'];
    if (id == null ||
        (rawOwner != null && (rawOwner is! int || rawOwner <= 0))) {
      return _failure('invalid_session_id');
    }
    final ownerRunId = rawOwner as int? ?? call.run.id;
    if (ownerRunId != call.run.id) {
      late final AgentRun ownerRun, caller;
      try {
        ownerRun = await _runs.getRun(ownerRunId);
        caller = await _runs.getRun(call.run.id);
        // log-hygiene: ignore _failure returns browser_close_owner_unavailable to the runtime tool caller.
      } on StateError {
        return _failure('browser_close_owner_unavailable');
      }
      call.throwIfCancelled();
      final ownerMetadata = _runs.decodeMetadataWithValidity(ownerRun.metadata);
      final callerMetadata = _runs.decodeMetadataWithValidity(caller.metadata);
      final ownerProject = ownerMetadata.metadata['attachedProjectId'];
      final callerProject = callerMetadata.metadata['attachedProjectId'];
      if (ownerMetadata.isMalformed ||
          callerMetadata.isMalformed ||
          (ownerProject != null &&
              (ownerProject is! int || ownerProject <= 0)) ||
          (callerProject != null &&
              (callerProject is! int || callerProject <= 0)) ||
          caller.conversationId == null ||
          ownerRun.conversationId == null ||
          caller.conversationId != ownerRun.conversationId ||
          callerProject != ownerProject ||
          caller.status != AgentRunStatus.running) {
        return _failure('browser_close_owner_mismatch');
      }
    }
    if (!_browser.ownsCloseSession(runId: ownerRunId, sessionId: id)) {
      return _failure('invalid_session_id');
    }
    call.throwIfCancelled();
    try {
      await bounded<void>(
        _browser.closeSession(id),
        within: _browser.cleanupTimeout,
        onTimeout: LogEvents.agentBrowserSessionCleanupTimedOut,
        fields: {
          'runRef': LogValue.ref(LogRef.rowId(ownerRunId)),
          'sessionRef': LogValue.ref(LogRef.opaque(id)),
          'stage': LogValue.token('explicit_close'),
        },
      );
    } on TimeoutException {
      // The tool reports unknown; only the real close can release the lease.
      throw const BrowserSessionException.timedOut();
    }
    return AgentCapabilityResult.ok({'status': 'closed', 'session_id': id});
  }

  AgentCapabilityResult _guardedResult(
    BrowserAxSnapshot page,
    Map<String, dynamic> data,
  ) => BrowserGuardedCapabilityResult(
    data: data,
    targetIdentities: _browserTargetIdentities(page),
    interactiveNodeCount: page.nodes.where((node) => node.actionable).length,
  );

  AgentCapabilityResult _snapshotResult(
    BrowserAxSnapshot snapshot, {
    required String status,
    required String action,
    String? requestedUrl,
    bool includeStateDigest = true,
  }) {
    final finalUrl = WebExtractor.resultUrl(snapshot.url.toString());
    final requested = requestedUrl == null
        ? null
        : WebExtractor.resultUrl(requestedUrl);
    final identity = <String, Object?>{
      ..._browser.tabMetadata(snapshot.sessionId),
      if (_browser.pageActionsAvailable(snapshot.sessionId)
          case final available?) ...{
        'actions_available': available,
        'read_only': !available,
        if (!available &&
            _browser.pageActionsUnavailableReason(snapshot.sessionId) ==
                'browser_actions_require_webview_update')
          'recovery_hint': _updateWebViewHint(),
      },
      'features': _browser.featureFacts(snapshot.sessionId),
      'requested_url': ?requested,
      'final_url': finalUrl,
      if (requestedUrl != null)
        'redirected': !sameWebUrl(requestedUrl, snapshot.url.toString()),
    };
    includeStateDigest &= !snapshot.isContinuation && !snapshot.scanChunk;
    final pageFailure = snapshot.isContinuation
        ? null
        : webPageFailure(
            text: snapshot.text,
            title: snapshot.title,
            headings: snapshot.nodes
                .where((node) => node.role == 'heading' && node.level == 1)
                .map((node) => node.name),
            truncated:
                snapshot.truncated ||
                snapshot.nextOffset != null ||
                snapshot.offset > 0 ||
                snapshot.scanChunk,
          );
    final recovery = _recoveryResult(snapshot);
    if (recovery != null) {
      return AgentCapabilityResult(
        data: {...recovery.data, ...identity},
        error: recovery.error,
      );
    }
    return _guardedResult(snapshot, {
      'status': status,
      'action_name': action,
      'action_type': action,
      ...snapshot.toToolJson(),
      if (includeStateDigest)
        'page_url_digest': _browserUrlDigest(snapshot.url, snapshot.sessionId),
      if (includeStateDigest) 'state_digest': _browserStateDigest(snapshot),
      ...identity,
      'host': snapshot.url.host,
      'path': snapshot.url.path,
      if (pageFailure != null) ...{
        'page_status': 'error_page',
        'error_type': pageFailure,
        'stage': 'page',
        'recovery':
            'Use the site search or links, or another source; this error page verifies no facts.',
      },
    });
  }

  AgentCapabilityResult? _recoveryResult(
    BrowserAxSnapshot snapshot, {
    Map<String, Object?> receipts = const {},
  }) {
    if (snapshot.isContinuation || snapshot.scanChunk) return null;
    final byRef = {for (final node in snapshot.nodes) node.ref: node};
    bool below(BrowserAxNode node, String ancestorRef) {
      BrowserAxNode? current = node;
      for (var depth = 0; current != null && depth < 100; depth++) {
        if (current.ref == ancestorRef) return true;
        current = byRef[current.parent];
      }
      return false;
    }

    String? parentForm(BrowserAxNode node) {
      BrowserAxNode? current = node;
      for (var depth = 0; current != null && depth < 100; depth++) {
        if (current.role == 'form') return current.ref;
        current = byRef[current.parent];
      }
      return null;
    }

    final visibleSensitive = snapshot.nodes
        .where(
          (node) =>
              node.view == 'visible' &&
              ['credential', 'otp'].contains(node.sensitive),
        )
        .toList();
    final mainRefs = snapshot.nodes
        .where((node) => node.role == 'main')
        .map((node) => node.ref)
        .toList();
    final authPath = RegExp(
      r'/(login|signin|auth|accounts)(/|$)',
      caseSensitive: false,
    ).hasMatch(snapshot.url.path);
    final login = visibleSensitive.any((field) {
      final form = parentForm(field);
      final outside = snapshot.nodes
          .where(
            (node) =>
                node.actionable &&
                node.view == 'visible' &&
                node.ref != field.ref &&
                (form == null || !below(node, form)),
          )
          .length;
      final inMain =
          mainRefs.isEmpty || mainRefs.any((mainRef) => below(field, mainRef));
      return inMain && outside <= 4 ||
          authPath && field.sensitive == 'credential';
    });
    final captcha =
        RegExp(r'\bcaptcha\b', caseSensitive: false).hasMatch(snapshot.title) ||
        snapshot.frames.any(
          (frame) => RegExp(
            r'(recaptcha|hcaptcha|turnstile)',
            caseSensitive: false,
          ).hasMatch(frame.origin),
        );
    if (login || captcha) {
      final reason = login
          ? AgentBrowserBlockedReason.loginRequired
          : AgentBrowserBlockedReason.captchaRequired;
      return AgentCapabilityResult.ok({
        ..._browser.tabMetadata(snapshot.sessionId),
        ...receipts,
        'status': 'needs_user',
        'code': 'NEEDS_USER',
        'error_type': reason.jsonName,
        'session_id': snapshot.sessionId,
        'host': snapshot.url.host,
        'path': snapshot.url.path,
        ...browserRecoveryResultFields(
          reason: reason,
          action: AgentBrowserRecoveryAction.openBrowser,
          sessionId: snapshot.sessionId,
          host: snapshot.url.host,
          path: snapshot.url.path,
        ),
      });
    }
    return null;
  }

  BrowserAxNode? _node(BrowserAxSnapshot snapshot, String ref) {
    for (final node in snapshot.nodes) {
      if (node.ref == ref) return node;
    }
    return null;
  }

  String? _sessionId(AgentCapabilityCall call) =>
      _string(call.arguments['session_id'], 120);
}

AppLocalizations _browserLocalizations() {
  final locale = PlatformDispatcher.instance.locale;
  final exact = AppLocalizations.supportedLocales.where(
    (candidate) =>
        candidate.languageCode == locale.languageCode &&
        candidate.countryCode == locale.countryCode,
  );
  final supported = exact.isNotEmpty
      ? exact.first
      : AppLocalizations.supportedLocales.firstWhere(
          (candidate) => candidate.languageCode == locale.languageCode,
          orElse: () => const Locale('en'),
        );
  return lookupAppLocalizations(supported);
}

String _updateWebViewHint() =>
    _browserLocalizations().agentBrowserUpdateWebViewHint;

// Follow-up reads use current selection facts; only this action's receipts
// cross the read boundary, and the next tool result cannot repeat them.
Map<String, Object?> _tabActionReceipts(Map<String, Object?> facts) => {
  for (final key in ['new_tab_ids', 'popup_limit', 'popup_url'])
    if (facts.containsKey(key)) key: facts[key],
};

Map<String, String> _approvedPayload(BrowserEffectClassification effect) => {
  'url': effect.actionUrl,
  'method': effect.method,
  'enctype': effect.enctype.split(';').first,
  'digest': sha256
      .convert(utf8.encode(jsonEncode(effect.payloadFields)))
      .toString(),
};

String _outcomeError(BrowserActionCode code) => switch (code) {
  BrowserActionCode.staleRef => 'stale_ref',
  BrowserActionCode.notVisible => 'not_visible',
  BrowserActionCode.covered => 'covered',
  BrowserActionCode.disabled => 'disabled',
  BrowserActionCode.frameUnavailable => 'frame_unavailable',
  BrowserActionCode.needsNative => 'needs_native',
  BrowserActionCode.needsUser => 'manual_input_required',
  BrowserActionCode.timeout => 'timeout',
  BrowserActionCode.invalid => 'browser_invalid_request',
  BrowserActionCode.ok => 'ok',
};

String? _string(Object? raw, int max, {bool allowEmpty = false}) {
  if (raw is! String || raw.length > max || !allowEmpty && raw.isEmpty) {
    return null;
  }
  return raw;
}

int _integer(Object? raw, int fallback, int min, int max) =>
    raw is int ? raw.clamp(min, max) : fallback;

int? _nullableInteger(Object? raw, int min, int max) =>
    raw is int ? raw.clamp(min, max) : null;

List<String>? _strings(Object? raw, int max) {
  if (raw is! List ||
      raw.length > max ||
      raw.any((item) => item is! String || item.length > 200)) {
    return null;
  }
  return raw.cast<String>();
}

Map<String, dynamic> _field(String type, String description) => {
  'type': type,
  'description': description,
};

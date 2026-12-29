// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/foundation.dart' show TargetPlatform, kIsWeb;

import '../../../browser/agent_browser_session_service.dart';
import '../../../../../features/workspace/domain/workspace_file_store.dart';
import '../../contracts/capability_gateway.dart';
import '../../contracts/tool_surface.dart';
import '../../../browser/in_app_webview_browser_session_engine.dart';
import '../media/image_result.dart';
import '../../tool_schemas/browser_tool_schemas.dart';
import 'browser_tool_state.dart';
import '../../loop/browser_progress_guard.dart';
import '../../../../../features/agent/domain/runtime/session_message.dart';

/// The existing browser engine behind the Hermes browser names.
class BrowserRuntimeToolFamily implements RuntimeToolFamily {
  BrowserRuntimeToolFamily(this.files, {this.engine});

  /// Supplies the browser engine when its read transport is available.
  /// Without an engine, optional reads remain absent from the model surface.
  final BrowserSessionEngine? Function()? engine;

  final WorkspaceFileStore Function() files;

  static final names = [
    'browser_navigate',
    'browser_snapshot',
    'browser_click',
    'browser_type',
    'browser_scroll',
    'browser_back',
    'browser_press',
    'browser_vision',
    'browser_get_images',
    'browser_console',
    'browser_dialog',
    'browser_select',
    ...browserAdditionalToolSchemas.keys.where(
      (name) => name != 'browser_select',
    ),
  ];

  @override
  String get familyId => 'browser';

  @override
  Map<String, ToolAdapter> get adapters => {
    'browser': BrowserToolAdapter('browser', files),
  };

  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async {
    if (kIsWeb ||
        !(request.platform == TargetPlatform.linux ||
            BrowserPlatformCapabilities(request.platform).canOpen)) {
      return [];
    }
    final structuredReads =
        engine?.call() is BrowserStructuredReadSessionEngine;
    return [
      for (final name in names)
        if (name != 'browser_dropdown_options' || structuredReads)
          if (name != 'browser_vision' || request.model.supportsVision)
            RuntimeToolSpec(
              name: name,
              functionSchema: browserSchemaForFeatures(
                schemas.functionSchema(name),
                structuredReads: structuredReads,
                coordinateActions:
                    engine?.call() is BrowserCoordinateTargetEngine,
                snapshotContinuation:
                    engine?.call() is BrowserContinuationSnapshotEngine,
              ),
              binding: const KernelAdapterBinding('browser'),
              parallelClass: ToolParallelClass.barrier,
              effectClass:
                  name == 'browser_snapshot' ||
                      name == 'browser_vision' ||
                      name == 'browser_get_images' ||
                      name == 'browser_console' ||
                      browserReadToolNames.contains(name)
                  ? ToolEffectClass.readOnly
                  : ToolEffectClass.external,
              kernelNames: const {
                'agent_browser_upload',
                'agent_browser_tabs',
                'agent_browser_close',
                'agent_browser_open',
                'agent_browser_navigate',
                'agent_browser_snapshot',
                'agent_browser_extract',
                'agent_browser_click',
                'agent_browser_type',
                'agent_browser_scroll',
                'agent_browser_select',
                'agent_browser_check',
                'agent_browser_wait',
                'agent_browser_search',
                'agent_browser_find',
                'agent_browser_dropdown_options',
                'agent_browser_press',
                'agent_browser_screenshot',
                'agent_browser_get_images',
                'agent_browser_console',
                'agent_browser_dialog',
                'agent_browser_dialog_inspect',
              },
              familyId: familyId,
              untrustedOutput: true,
            ),
    ];
  }
}

/// Translates a Hermes browser call and keeps the current session in state.
class BrowserToolAdapter implements ToolAdapter {
  const BrowserToolAdapter(this.adapterId, this.files);

  @override
  final String adapterId;
  final WorkspaceFileStore Function() files;

  String? _session(ToolInvocationContext ctx) =>
      ctx.state.read('runId') == ctx.turn.run.id
      ? ctx.state.read('sessionId') as String?
      : null;

  PlannedKernelInvocation? _call(ToolInvocationContext ctx) {
    final toolName = ctx.toolName;
    final session = _session(ctx);
    if (session == null && toolName != 'browser_navigate') return null;
    final args = <String, Object?>{'session_id': ?session};
    final raw = normalizeBrowserToolArguments(toolName, ctx.arguments);
    final ref = raw['ref'];
    if (ref is String) {
      args['ref'] = ref.startsWith('@') ? ref.substring(1) : ref;
    }
    final name = switch (toolName) {
      'browser_navigate' when session == null => 'agent_browser_open',
      'browser_navigate' ||
      'browser_back' ||
      'browser_forward' ||
      'browser_reload' => 'agent_browser_navigate',
      'browser_snapshot'
          when raw['full'] == true &&
              !const [
                'offset',
                'continuation',
                'since_rev',
                'interactive_only',
              ].any(raw.containsKey) =>
        'agent_browser_extract',
      'browser_snapshot' => 'agent_browser_snapshot',
      'browser_vision' => 'agent_browser_screenshot',
      'browser_get_images' => 'agent_browser_get_images',
      'browser_console' => 'agent_browser_console',
      'browser_select' => 'agent_browser_select',
      'browser_dialog' when raw['action'] == 'inspect' =>
        'agent_browser_dialog_inspect',
      _ => 'agent_$toolName',
    };
    for (final key in browserForwardedArguments) {
      if (raw.containsKey(key)) args[key] = raw[key];
    }
    switch (toolName) {
      case 'browser_find':
        if (raw['query'] != null) args['name'] = raw['query'];
      case 'browser_navigate':
        args['url'] = raw['url'];
      case 'browser_back':
        args['direction'] = 'back';
      case 'browser_forward':
        args['direction'] = 'forward';
      case 'browser_reload':
        args['direction'] = 'reload';
      case 'browser_type':
        args['text'] = raw['text'];
        args['clear'] = raw['clear'] ?? true;
      case 'browser_press':
        args['key'] = raw['key'];
      case 'browser_scroll':
        if (raw['direction'] != null) args['direction'] = raw['direction'];
        args['amount'] = raw['amount'] ?? 500;
      case 'browser_select':
        args['values_or_labels'] = raw['values'];
      case 'browser_tabs':
        args['action'] = raw['action'];
        if (raw['url'] != null) args['url'] = raw['url'];
      case 'browser_dialog':
        if (raw['action'] != 'inspect') {
          args['accept'] = raw['action'] == 'accept';
        }
        if (raw['prompt_text'] != null) {
          args['prompt_text'] = raw['prompt_text'];
        }
      case 'browser_vision':
        args['annotate'] = raw['annotate'] == true;
      case 'browser_console':
        args['clear'] = raw['clear'] == true;
    }
    return PlannedKernelInvocation(name, args);
  }

  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) {
    if (ctx.toolName == 'browser_checkpoint') return const [];
    final call = _call(ctx);
    return call == null ? null : [call];
  }

  Future<ToolExecutionOutcome> _finish(
    ToolInvocationContext ctx,
    KernelInvocationResult result,
  ) async {
    await initializeBrowserRunState(ctx);
    final session = result.result.data['session_id'];
    if (session is String && session.isNotEmpty && !result.result.hasError) {
      await ctx.state.write('sessionId', session);
      await ctx.state.write('runId', ctx.turn.run.id);
    }
    if (ctx.toolName == 'browser_close' && !result.result.hasError ||
        result.result.data['timed_out'] == true &&
            const {
              'browser_navigate',
              'browser_back',
              'browser_forward',
              'browser_reload',
            }.contains(ctx.toolName) ||
        result.result.data['error_type'] == 'browser_session_not_found' ||
        result.result.data['error_type'] == 'invalid_session_id') {
      await ctx.state.write('sessionId', null);
      await ctx.state.write('runId', null);
    }
    final outcome = await browserKernelOutcome(ctx, result);
    if (outcome.outcome == SessionToolOutcome.denied) return outcome;
    if (ctx.toolName == 'browser_vision') {
      return imageToolOutcome(
        ctx,
        result,
        files,
        extraData: {
          'evidence_id': browserEvidenceId(ctx),
          'unknown_effects': ctx.state.read('unknownEffects') == true,
        },
      );
    }
    final resultData = result.result;
    if (resultData is! BrowserGuardedCapabilityResult) return outcome;
    return ToolExecutionOutcome(
      content: outcome.content,
      images: outcome.images,
      outcome: outcome.outcome,
      effect: outcome.effect,
      display: {...outcome.display, 'browserGuard': resultData.guardData},
      admissionFailure: outcome.admissionFailure,
      onResultConsumed: outcome.onResultConsumed,
      onResultPersisted: outcome.onResultPersisted,
      stageResultPersistence: outcome.stageResultPersistence,
      deferResultConsumption: outcome.deferResultConsumption,
    );
  }

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    if (ctx.toolName == 'browser_console' &&
        ctx.arguments.containsKey('expression')) {
      return ToolExecutionOutcome.error(
        'JavaScript evaluation is unavailable. Use browser_snapshot for page state.',
      );
    }
    final problems = browserToolArgumentProblems(ctx.toolName, ctx.arguments);
    if (problems.isNotEmpty) {
      return ToolExecutionOutcome(
        content: jsonEncode({
          'error': 'Invalid browser arguments.',
          'code': 'browser_invalid_request',
          'error_code': 'browser_invalid_request',
          'hint': 'Fix the listed arguments and retry.',
          'problems': problems,
        }),
        outcome: SessionToolOutcome.error,
        effect: SessionEffect.none,
      );
    }
    if (ctx.toolName == 'browser_checkpoint') {
      return saveBrowserCheckpoint(ctx);
    }
    if (_session(ctx) != null &&
        ctx.state.read('unknownEffects') == true &&
        browserCanSubmit(ctx.toolName, ctx.arguments) &&
        !const {
          'browser_close',
          'browser_navigate',
          'browser_back',
          'browser_forward',
          'browser_reload',
        }.contains(ctx.toolName)) {
      return ToolExecutionOutcome.error(
        'An earlier browser effect is unknown. Do not replay it.',
        code: 'outcome_unknown',
        effect: SessionEffect.none,
      );
    }
    final remembered = ctx.state.read('sessionId');
    final ownerRun = ctx.state.read('runId');
    if (remembered is String && ownerRun != ctx.turn.run.id) {
      if (ownerRun is int) {
        final closed = await ctx.kernel.call('agent_browser_close', {
          'session_id': remembered,
          'owning_run_id': ownerRun,
        });
        if (closed.result.hasError &&
            closed.result.data['error_type'] != 'invalid_session_id') {
          return ToolExecutionOutcome.fromKernel(closed);
        }
      }
      await ctx.state.write('sessionId', null);
      await ctx.state.write('runId', null);
    }
    final call = _call(ctx);
    if (call == null) {
      return ToolExecutionOutcome.error('Call browser_navigate first.');
    }
    final result = await ctx.kernel.call(call.kernelName, call.arguments);
    final stale =
        result.result.data['error_type'] == 'browser_session_not_found' ||
        result.result.data['error_type'] == 'invalid_session_id';
    if (stale) await _finish(ctx, result);
    if (stale &&
        ctx.toolName == 'browser_navigate' &&
        call.kernelName != 'agent_browser_open') {
      final fresh = _call(ctx)!;
      return _finish(
        ctx,
        await ctx.kernel.call(fresh.kernelName, fresh.arguments),
      );
    }
    return _finish(ctx, result);
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) => _finish(ctx, pausedResult);
}

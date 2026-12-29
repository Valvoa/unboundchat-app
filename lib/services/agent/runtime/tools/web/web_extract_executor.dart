// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../../../../features/agent/domain/agent_capability.dart';
import '../../../../../features/agent/domain/agent_permission.dart';
import '../../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../tools/public_url_fetch_transport.dart';
import '../../../../logging/app_logger.dart';
import '../../../../logging/log_events.dart';
import '../../../../logging/log_fields.dart';
import '../../../code/agent_code_sandbox.dart';
import '../../../trace/agent_fault_classifier.dart';
import '../../../trace/agent_tool_fault.dart';
import '../../contracts/run_context_registry.dart';
import '../../web/web_extractor.dart';
import '../files/pdf_text_layer_reader.dart';

/// One guarded URL read, including an application-owned local PDF source cache.
class RuntimeWebExtractExecutor implements AgentCapabilityExecutor {
  RuntimeWebExtractExecutor({
    required this.contexts,
    required this.files,
    AgentCodeSandbox? sandbox,
    PdfTextLayerReader? pdfReader,
    WebExtractor Function(WebExtractSpillWriter)? extractorFactory,
    this.timeout = const Duration(seconds: 30),
    @visibleForTesting this.elapsedTime,
  }) : pdfReader =
           pdfReader ??
           (sandbox == null ? null : PdfTextLayerReader(sandbox: sandbox)),
       _extractorFactory =
           extractorFactory ?? ((writer) => WebExtractor(spillWriter: writer));

  final RuntimeRunContextRegistry contexts;
  final WorkspaceFileStore Function() files;
  final PdfTextLayerReader? pdfReader;
  final Duration timeout;

  /// Controlled fixtures freeze the deadline until real SQL admission.
  final Duration Function()? elapsedTime;
  final WebExtractor Function(WebExtractSpillWriter) _extractorFactory;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'v2_web_extract_url',
    description: 'Extract one public page or bounded PDF text layer.',
    requiredPermissionCategory: AgentPermissionCategory.urlFetch,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
    egress: [AgentEgressField(argument: 'url', kind: AgentEgressKind.url)],
    parameters: {
      'type': 'object',
      'required': ['url'],
      'properties': {
        'url': {'type': 'string'},
        'char_limit': {'type': 'integer'},
      },
    },
  );

  static AgentCapabilityResult _failure(
    String code, {
    WorkspaceEntry? cache,
    String? url,
    String? stage,
    String? recovery,
    String? finalUrl,
    bool redirected = false,
  }) => AgentCapabilityResult(
    data: {
      'error_type': code,
      'url': ?url == null ? null : WebExtractor.resultUrl(url),
      'final_url': ?finalUrl == null ? null : WebExtractor.resultUrl(finalUrl),
      if (url != null) 'redirected': redirected,
      'stage': ?stage,
      'recovery': ?recovery,
      if (code == 'deadline_exceeded') 'retryable': true,
      'status': code == 'cancelled'
          ? 'cancelled'
          : code == 'deadline_exceeded'
          ? 'timedOut'
          : 'error',
      if (code == 'cancelled') 'cancelled': true,
      if (cache != null)
        'settled_source_cache': {..._source(cache), 'verified_readback': false},
    },
    error: code,
  );

  static AgentCapabilityResult _unknown(
    String? error, {
    WorkspaceEntry? cache,
    String? url,
    String? finalUrl,
    String? stage,
    bool redirected = false,
  }) => AgentCapabilityResult(
    data: {
      'url': ?url == null ? null : WebExtractor.resultUrl(url),
      'final_url': ?finalUrl == null ? null : WebExtractor.resultUrl(finalUrl),
      if (url != null) 'redirected': redirected,
      'stage': ?stage,
      'recovery': 'Inspect the workspace before retrying.',
      'outcome_unknown': true,
      'error_type': 'outcome_unknown',
      'error': error,
      if (cache != null)
        'settled_source_cache': {..._source(cache), 'verified_readback': false},
    },
    error: error ?? 'Page storage settlement is unknown.',
  );

  static Map<String, dynamic> _source(WorkspaceEntry entry) => {
    'path': entry.path.display,
    'file_uuid': entry.fileUuid,
    'revision': entry.revision,
    'sha256': entry.contentHash,
    'bytes': entry.sizeBytes,
  };

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    call.requireRequestCurrent?.call();
    final turn = contexts.lookup(call.run.id);
    if (turn == null) return _failure('runtime_context_missing');
    final url = call.arguments['url'];
    final rawLimit = call.arguments['char_limit'];
    if (url is! String ||
        url.isEmpty ||
        (rawLimit != null && rawLimit is! int)) {
      return _failure('web_extract_invalid_request');
    }
    var stage = 'extract';
    String? finalUrl;
    var redirected = false;
    AgentCapabilityResult failure(
      String code, {
      WorkspaceEntry? cache,
      String? recovery,
    }) => _failure(
      code,
      cache: cache,
      url: WebExtractor.resultUrl(url),
      finalUrl: finalUrl ?? WebExtractor.resultUrl(url),
      stage: stage,
      redirected: redirected,
      recovery:
          recovery ??
          switch (code) {
            'cancelled' =>
              'Read stopped. Resume only if the user wants to continue.',
            'pdf_read_unavailable' =>
              'Use the browser or another readable source; the offline PDF reader is unavailable.',
            _ => 'Retry later or find an alternate primary source.',
          },
    );
    final limit = (rawLimit as int? ?? 15000).clamp(2000, 500000);
    final operation = PdfReadOperation(
      timeout: timeout,
      elapsedTime: elapsedTime,
      check: () {
        call.throwIfCancelled();
        call.requireRequestCurrent?.call();
        if (!identical(contexts.lookup(call.run.id), turn) ||
            !turn.token.requestIsCurrent) {
          throw const AgentCapabilityCancelledException();
        }
      },
      cancellationSignals: [turn.token.cancelled, ?call.cancellationSignal],
    );
    WorkspaceEntry? cache;
    Future<WorkspaceEntry>? textPublication;
    try {
      await operation.wait(Future<void>.value());
      final extractor = _extractorFactory((_, content, checkCurrent) async {
        void requireCurrent() {
          checkCurrent();
          operation.requireCurrent();
        }

        operation.requireCurrent();
        final store = files();
        final publisher = store is WorkspaceOwnedCacheStore
            ? store as WorkspaceOwnedCacheStore
            : null;
        if (publisher == null) {
          throw const WorkspaceGuardedWriteUnavailable();
        }
        // Ignore the extractor's deterministic suggestion. Only the store can
        // select this generated absent-only application cache destination.
        textPublication = publisher.publishOwnedText(
          turn.workspace,
          content,
          checkCurrent: requireCurrent,
          originRunId: call.run.id,
        );
        cache = await textPublication;
        // Return the known commit receipt to the extractor before its Stop
        // check. Throwing here would misclassify a settled write as uncertain.
        // This executor rechecks authority after joining that same publication.
        return cache!.path.display;
      });
      WebExtractPage? extracted;
      late final WebExtractPage page;
      try {
        extracted = (await extractor.extract(
          [url],
          charLimit: limit,
          cancellationSignal: operation.cancellationSignal,
        )).single;
        page = extracted;
        finalUrl = page.finalUrl ?? page.url;
        redirected = page.redirected;
        stage = page.failureStage ?? stage;
      } finally {
        // Every exit path retains the exact mutation owner, including an
        // unexpected extractor failure after starting a real cache write.
        // A publication failure takes precedence: its settlement determines
        // whether an actual cache effect exists and must be reported.
        if (textPublication != null) {
          stage = 'cache_publication';
          cache = await textPublication;
        }
        if (extracted?.outcomeUnknown != true) operation.requireCurrent();
      }
      if (page.outcomeUnknown) {
        return _unknown(
          page.error,
          cache: cache,
          url: WebExtractor.resultUrl(url),
          finalUrl: finalUrl,
          stage: stage,
          redirected: redirected,
        );
      }
      operation.requireCurrent();
      if (page.status == WebExtractStatus.cancelled) {
        return failure('cancelled');
      }
      if (page.status == WebExtractStatus.timedOut) {
        return failure('deadline_exceeded', recovery: page.error);
      }
      if (page.status == WebExtractStatus.pdf) {
        final reader = pdfReader;
        final store = files();
        final publisher = store is WorkspaceOwnedCacheStore
            ? store as WorkspaceOwnedCacheStore
            : null;
        if (reader == null || publisher == null) {
          return failure('pdf_read_unavailable');
        }
        final bytes = page.pdfBytes!;
        final hash = sha256.convert(bytes).toString();
        operation.requireCurrent();
        stage = 'pdf_read';
        final text = await reader.read(
          bytes,
          operation,
          maxChars: limit.clamp(1, 24000),
          // Reserve escaped URLs, cache identity, continuation and page fields
          // before parsing; clipping is disclosed by the numbered PDF result.
          maxTextBytes:
              (30000 -
                      utf8
                          .encode(
                            jsonEncode({
                              'url': WebExtractor.resultUrl(page.url),
                              'final_url': page.finalUrl,
                              'content_type': page.contentType,
                            }),
                          )
                          .length -
                      2048)
                  .clamp(1, 24 * 1024),
        );
        operation.requireCurrent();
        // A mutation is never raced against a deadline. Its existing storage
        // owner and this executor remain alive through commit/rollback cleanup.
        final published = await publisher.publishOwnedPdf(
          turn.workspace,
          bytes,
          checkCurrent: operation.requireCurrent,
          originRunId: call.run.id,
        );
        cache = published;
        operation.requireCurrent();
        final readback = await operation.wait(
          store.readBytes(
            turn.workspace,
            published.path,
            maxBytes: 8 * 1024 * 1024,
          ),
        );
        final verified = await operation.wait(
          store.stat(turn.workspace, published.path),
        );
        if (verified == null ||
            verified.fileUuid != published.fileUuid ||
            verified.revision != published.revision ||
            verified.contentHash != hash ||
            verified.sizeBytes != bytes.length ||
            verified.mimeType != 'application/pdf' ||
            sha256.convert(readback).toString() != hash) {
          return failure('pdf_source_changed', cache: cache);
        }
        final output = <String, dynamic>{
          ...text,
          'url': WebExtractor.resultUrl(page.url),
          'final_url': WebExtractor.resultUrl(finalUrl),
          'redirected': redirected,
          'status': 'ok',
          'content_type': 'application/pdf',
          'response_content_type': page.contentType,
          'path': published.path.display,
          'source': _source(verified),
          'limitations': pdfTextLimitations,
          'continuation':
              'Use pdf_read with path and source file_uuid, revision and sha256 as expected identity fields.',
        };
        if (utf8.encode(jsonEncode(output)).length > 30000) {
          return failure('pdf_output_limit', cache: cache);
        }
        operation.requireCurrent();
        return AgentCapabilityResult.ok(output);
      }
      operation.requireCurrent();
      if (page.error?.startsWith('pdf_') ?? false) {
        return failure(page.error!);
      }
      final output = <String, dynamic>{
        'url': WebExtractor.resultUrl(page.url),
        'final_url': WebExtractor.resultUrl(finalUrl),
        'redirected': redirected,
        'redirect_url': ?page.redirectUrl == null
            ? null
            : WebExtractor.resultUrl(page.redirectUrl!),
        if (page.redirectUrlQueryOmitted) 'redirect_url_query_omitted': true,
        'status': page.status.name,
        'title': '',
        'content': page.content ?? '',
        if (page.failureCode != null) 'error_type': page.failureCode,
        if (page.failureStage != null) 'stage': page.failureStage,
        if (page.error != null) ...{
          'error': page.error,
          'recovery':
              'Use the error details to choose a retry, browser read or another source.',
        },
        if (page.redirectUrlQueryOmitted)
          'recovery':
              'Use browser_navigate on the original URL to follow redirects '
              'to the exact page; redirect_url has no query.',
        if (page.failureCode == 'page_not_found' ||
            page.failureCode == 'page_error') ...{
          'page_status': 'error_page',
          'recovery':
              'Use the site search or links, or another source; this error page verifies no facts.',
        },
        if (page.truncated) 'truncated': true,
        if (cache != null)
          'source_cache': {..._source(cache!), 'verified_readback': false},
      };
      // Empty HTML has not supplied readable source evidence; report an error
      // so the model can switch to the browser instead of claiming a read.
      return AgentCapabilityResult(
        data: output,
        faultCode: page.fault?.code,
        faultStage: page.fault?.stage.name,
        errorCause: page.fault?.message,
        errorOrigin: page.fault?.origin,
        policyDenied: page.fault?.policyDenied ?? false,
        unknownEffect:
            page.outcomeUnknown || (page.fault?.unknownEffect ?? false),
        error:
            page.status == WebExtractStatus.error ||
                page.status == WebExtractStatus.empty
            ? page.error ?? 'web_extract_failed'
            : null,
      );
      // log-hygiene: ignore The tool exposes the deadline and any already-settled cache identity.
    } on WorkspaceGuardedPublicationUncertain {
      return _unknown(
        'Page storage may have completed after cancellation.',
        cache: cache,
        url: WebExtractor.resultUrl(url),
        finalUrl: finalUrl ?? WebExtractor.resultUrl(url),
        stage: stage,
        redirected: redirected,
      );
      // log-hygiene: ignore The tool exposes unavailable safe storage to the model.
    } on WorkspaceGuardedWriteUnavailable {
      return failure('web_extract_cache_unavailable', cache: cache);
      // log-hygiene: ignore The tool exposes cancellation and settled cache identity.
    } on PublicUrlFetchCancelled {
      return failure('cancelled', cache: cache);
      // log-hygiene: ignore The tool exposes the deadline and settled cache identity.
    } on TimeoutException {
      return failure('deadline_exceeded', cache: cache);
      // log-hygiene: ignore The tool exposes the deadline and any already-settled cache identity.
    } on PdfReadDeadline {
      return failure('deadline_exceeded', cache: cache);
      // log-hygiene: ignore The tool exposes cancellation and any already-settled cache identity.
    } on AgentCapabilityCancelledException {
      return failure('cancelled', cache: cache);
      // log-hygiene: ignore The offline reader's typed failure is exposed to the model.
    } on PdfTextLayerFailure catch (error) {
      return failure(error.code, cache: cache);
      // log-hygiene: ignore The store's typed error code is exposed to the model.
    } on WorkspaceException catch (error) {
      return failure(error.errorCode, cache: cache);
    } on FormatException catch (error) {
      AppLogger.instance.event(
        LogEvents.toolsUrlFetchDegraded,
        fields: {
          'failureType': LogValue.errorType(error),
          'phase': LogValue.token(stage),
        },
      );
      return failure(
        'response_format_invalid',
        cache: cache,
        recovery:
            'Use the browser to read this source, or find an alternate primary source.',
      );
    } on Object catch (error) {
      final fault = AgentFaultClassifier.exception(
        error,
        origin: 'web_extract.executor',
      );
      if (fault.code == AgentFaultCode.storageFailed) {
        AppLogger.instance.event(
          LogEvents.toolsUrlFetchDegraded,
          fields: {
            'failureType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(fault.code),
            'origin': LogValue.token(fault.origin),
            'phase': LogValue.token(stage),
          },
        );
        // Keep settled cache receipts even when a later read fails. The kernel
        // adds localized recovery and reports the same sanitized storage cause.
        return AgentCapabilityResult(
          data: failure(fault.code, cache: cache).data,
          error: fault.code,
          faultCode: fault.code,
          faultStage: fault.stage.name,
          errorCause: fault.message,
          errorOrigin: fault.origin,
        );
      }
      AppLogger.instance.event(
        LogEvents.toolsUrlFetchDegraded,
        fields: {
          'failureType': LogValue.errorType(error),
          'phase': LogValue.token(stage),
        },
      );
      return failure(
        'web_extract_failed',
        cache: cache,
        recovery:
            'This source was not read. Use the browser or an alternate primary source.',
      );
    } finally {
      operation.dispose();
    }
  }
}

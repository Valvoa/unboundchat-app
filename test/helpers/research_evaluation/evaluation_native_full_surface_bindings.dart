// SPDX-License-Identifier: MIT
// Evaluation-only composition; captured replay is not live browser discovery.
import 'dart:io';

import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_download.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_v2_capabilities.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_session_engine.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_process.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_scope.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/pdf_read_executor.dart';
import 'package:unboundchat/services/agent/runtime/tools/media/vision_executor.dart';

import '../research_native/captured_browser_fixture.dart';

import 'evaluation_full_surface_profile.dart';
import 'evaluation_ocr_ui_bindings.dart';
import 'evaluation_surface_disclosure.dart';
import 'evaluation_vision_url_bindings.dart';
import 'research_evaluation_harness.dart';

/// Supplies actual executors to the existing owner, which owns code, documents,
/// reminders and cron. Caller supplies and owns the guarded URL transport.
class EvaluationNativeFullSurfaceBindings {
  EvaluationNativeFullSurfaceBindings({
    required this.browserPaths,
    required this.browserOwnerDirectory,
    required this.browserHostLookup,
    required this.browserProfileDirectory,
    required this.visionUrlTransport,
    required this.admissionFactory,
    required this.ownScope,
    required this.codeSandbox,
  });

  final PlaywrightBrowserPaths browserPaths;
  final Directory browserOwnerDirectory;
  final Future<List<InternetAddress>> Function(String) browserHostLookup;
  final String browserProfileDirectory;
  final PublicUrlFetchTransport visionUrlTransport;
  final AiTransferClientAdmission Function(ResearchEvaluationDependencies)
  admissionFactory;
  final AiTransferConsentScope ownScope;
  final AgentCodeRpcSandbox Function() codeSandbox;
  ResearchEvaluationHarness? _harness;
  AiTransferClientAdmission? _admission;
  PlaywrightBrowserSessionEngine? _browser;

  ResearchEvaluationHarness get harness =>
      _harness ?? (throw StateError('native_surface_not_composed'));
  AiTransferClientAdmission get transferAdmission =>
      _admission ?? (throw StateError('native_surface_identity_not_bound'));

  List<EvaluationSurfaceComponent> get components => [
    EvaluationSurfaceComponent(
      name: 'browser',
      disclosure: const {
        'native_executors': true,
        'semantic_branches': {'browser': 'native_playwright_captured_replay'},
        'provider_boundary': 'finite captured HTTP; controlled public DNS',
        'live_discovery': false,
        'product_policy_equivalence': false,
      },
      executors: (d) {
        if (_browser != null) throw StateError('native_surface_already_bound');
        final engine = PlaywrightBrowserSessionEngine(
          paths: browserPaths,
          channelFactory: (authorize) => CapturedBrowserProcess(
            fixtureRoot: browserOwnerDirectory.parent,
            ownedDirectory: browserOwnerDirectory,
            paths: browserPaths,
            authorize: authorize,
          ),
          hostLookup: browserHostLookup,
          persistentSignIn: () async => false,
          profileDirectory: browserProfileDirectory,
        );
        _browser = engine;
        final service = AgentBrowserSessionService(
          engine: engine,
          saveDownload: (runId, path, name, bytes, mime) async {
            final run = await d.runs.getRun(runId);
            final file = await d.runFiles.addFileFromPath(
              run: run,
              sourcePath: path,
              fileName: name,
              kind: AgentWorkspaceFileKind.data,
              mimeType: mime,
              extractText: false,
            );
            return AgentBrowserDownloadedFile(
              fileId: file.id,
              name: file.fileName,
              bytes: file.fileSize,
            );
          },
        );
        return [
          for (final name in browserV2ToolNames)
            AgentBrowserV2Capability(name, service, d.runs, d.permissions),
        ];
      },
      compose: (graph, registerCleanup) async {
        _harness = graph.harness;
        registerCleanup(_browser!.dispose);
      },
    ),
    EvaluationSurfaceComponent(
      name: 'ocr_ui',
      disclosure: evaluationOcrUiDisclosure,
      executors: (d) {
        if (_admission != null) {
          throw StateError('native_surface_already_bound');
        }
        final admission = admissionFactory(d);
        _admission = admission;
        return evaluationOcrUiBindings(
          d,
          EvaluationOcrOwnTransport(
            model: () => harness.model,
            admission: admission,
            ownScope: ownScope,
          ),
        );
      },
      compose: (graph, registerCleanup) async {
        _harness = graph.harness;
      },
    ),
    EvaluationSurfaceComponent(
      name: 'vision_url',
      disclosure: const {
        'native_executors': true,
        'semantic_branches': {
          'url': 'native_guarded_transport',
          'file': 'native_workspace_and_project_image_attachment',
          'data': 'native_image_attachment',
          'pdf_read': 'native_workspace_and_project_bundled_text_layer',
        },
        'provider_boundary': 'caller-owned guarded finite transport',
      },
      executors: (d) => [
        ...evaluationVisionUrlBindings(d, transport: visionUrlTransport),
        RuntimeVisionFileExecutor(contexts: d.contexts, files: () => d.files),
        RuntimeVisionFileExecutor(
          contexts: d.contexts,
          files: () => d.files,
          project: true,
        ),
        RuntimeVisionDataExecutor(d.contexts),
        for (final name in ['v2_pdf_read', 'v2_project_pdf_read'])
          RuntimePdfReadExecutor(
            name: name,
            store: d.files,
            contexts: d.contexts,
            sandbox: codeSandbox(),
          ),
      ],
      compose: (graph, registerCleanup) async {
        _harness = graph.harness;
      },
    ),
  ];
}

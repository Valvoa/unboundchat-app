// SPDX-License-Identifier: MIT
import '../../../../../features/workspace/domain/workspace_path.dart';
import '../../contracts/capability_gateway.dart';
import '../../contracts/tool_surface.dart';
import 'file_tool_family.dart';
import 'pdf_read_executor.dart';

/// UnboundChat extension over the existing local file capability boundary.
class PdfToolFamily implements RuntimeToolFamily {
  const PdfToolFamily(this.available);
  final bool available;
  @override
  String get familyId => 'pdf';
  @override
  Map<String, ToolAdapter> get adapters => const {'pdf_read': PdfReadAdapter()};
  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => available
      ? [
          const RuntimeToolSpec(
            name: 'pdf_read',
            functionSchema: {
              'type': 'function',
              'function': {
                'name': 'pdf_read',
                'description':
                    'Read bounded numbered text-layer pages from a local PDF. '
                    'Use next_page/next_char and reuse source.file_uuid/revision/'
                    'sha256 as expected_file_uuid/expected_revision/'
                    'expected_sha256 for continuation. When returned pages have '
                    'no_extractable_text, call ocr_extract with the same path '
                    '(the result gives exact next_tool arguments); do not retry '
                    'code, raw binary reads or vision tools. This tool does not '
                    'perform OCR or reconstruct mathematical layout.',
                'parameters': pdfReadParameters,
              },
            },
            binding: KernelAdapterBinding('pdf_read'),
            parallelClass: ToolParallelClass.pathScopedReader,
            effectClass: ToolEffectClass.readOnly,
            kernelNames: {'v2_pdf_read', 'v2_project_pdf_read'},
            familyId: 'pdf',
            untrustedOutput: true,
          ),
        ]
      : [];
}

/// Routes PDF reads to the chat or project kernel using the workspace path.
class PdfReadAdapter implements ToolAdapter {
  const PdfReadAdapter();
  @override
  String get adapterId => 'pdf_read';
  PlannedKernelInvocation? _call(ToolInvocationContext ctx) {
    final raw = ctx.arguments['path'];
    final path = raw is String ? WorkspacePath.tryParse(raw) : null;
    return path == null
        ? null
        : PlannedKernelInvocation(fileKernelName('pdf_read', path), {
            ...ctx.arguments,
            'path': path.display,
          });
  }

  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) {
    final call = _call(ctx);
    return call == null ? null : [call];
  }

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    final call = _call(ctx);
    if (call == null) {
      return ToolExecutionOutcome.error(
        'Invalid workspace path.',
        code: 'workspace_path_invalid',
      );
    }
    return ToolExecutionOutcome.fromKernel(
      await ctx.kernel.call(call.kernelName, call.arguments),
    );
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) async => ToolExecutionOutcome.fromKernel(pausedResult);
}

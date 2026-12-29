// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

/// Extracts bounded text from a document already stored in the run workspace.
class AgentExtractDocumentCapability extends WorkspaceCapability {
  const AgentExtractDocumentCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_extract_document',
    description:
        'Extract bounded text from a stored workspace document. This can only '
        'read files already in the agent workspace by file_id or exact file_name.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceContentRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'max_chars': {'type': 'integer', 'minimum': 1000, 'maximum': 200000},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveFile(call);
    final file = resolved.file;
    if (file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Workspace file not found.',
      );
    }
    final maxChars = intArg(
      call,
      'max_chars',
      fallback: 30000,
      min: 1000,
      max: maxDocumentChars,
    );
    final text = await readWorkspaceText(
      call,
      file,
      maxChars: maxChars,
      requireExtractedOrText: true,
    );
    call.throwIfCancelled();
    return AgentCapabilityResult.ok({
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'content': text.content,
      'supported': text.supported,
      'extraction_status': text.extractionStatus,
      'truncated': text.truncated,
      'returned_chars': text.content.length,
      'total_chars': text.totalChars,
    });
  }
}

/// Produces deterministic counts, headings, and excerpts for a workspace document.
class AgentSummarizeDocumentCapability extends WorkspaceCapability {
  const AgentSummarizeDocumentCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_summarize_document',
    description:
        'Create a deterministic, non-AI summary of a stored workspace document: '
        'counts, extraction status, headings, and bounded excerpts.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceContentRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'properties': {
        'file_id': {'type': 'string'},
        'file_name': {'type': 'string'},
        'max_excerpt_chars': {
          'type': 'integer',
          'minimum': 200,
          'maximum': 4000,
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final resolved = await resolveFile(call);
    final file = resolved.file;
    if (file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Workspace file not found.',
      );
    }
    final maxExcerptChars = intArg(
      call,
      'max_excerpt_chars',
      fallback: 1200,
      min: 200,
      max: 4000,
    );
    final text = await readWorkspaceText(
      call,
      file,
      maxChars: maxDocumentChars,
      requireExtractedOrText: true,
    );
    call.throwIfCancelled();
    if (!text.supported) {
      return AgentCapabilityResult.ok({
        'file_id': file.syncId ?? file.id.toString(),
        'file_name': file.fileName,
        'supported': false,
        'extraction_status': text.extractionStatus,
        'summary': {
          'char_count': 0,
          'word_count': 0,
          'line_count': 0,
          'paragraph_count': 0,
          'headings': const [],
          'excerpts': const [],
        },
      });
    }
    final summary = documentSummary(text.content, maxExcerptChars);
    return AgentCapabilityResult.ok({
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'supported': true,
      'extraction_status': text.extractionStatus,
      'truncated': text.truncated,
      'total_chars': text.totalChars,
      'summary': summary,
    });
  }
}

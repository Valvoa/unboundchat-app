// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../../features/workspace/domain/workspace_path.dart';
import '../../contracts/capability_gateway.dart';
import '../../contracts/tool_surface.dart';

/// Persists kernel image attachments so a later model call can see them.
Future<ToolExecutionOutcome> imageToolOutcome(
  ToolInvocationContext ctx,
  KernelInvocationResult result,
  WorkspaceFileStore Function() files, {
  Map<String, Object?> extraData = const {},
  Map<int, WorkspaceEntry> publishedImages = const {},
}) async {
  final images = <SessionImagePart>[];
  ctx.turn.token.throwIfCancelled();
  const uuid = Uuid();
  for (var i = 0; i < result.result.imageAttachments.length; i++) {
    final attachment = result.result.imageAttachments[i];
    final extension = switch (attachment.mimeType) {
      'image/jpeg' => 'jpg',
      'image/png' => 'png',
      'image/webp' => 'webp',
      'image/gif' => 'gif',
      _ => null,
    };
    if (extension == null) {
      return ToolExecutionOutcome.error(
        'Unsupported image format.',
        code: 'unsupported_format',
      );
    }
    final path = WorkspacePath.parse('/chat/.images/${uuid.v4()}.$extension');
    final entry =
        publishedImages[i] ??
        await files().writeBytes(
          ctx.turn.workspace,
          path,
          base64Decode(attachment.base64Data),
          mimeType: attachment.mimeType,
          actor: WorkspaceActor.agent,
          originRunId: ctx.turn.run.id,
          expectation: const WorkspaceFileExpectation.absent(),
          beforePublication: ctx.turn.token.throwIfCancelled,
        );
    ctx.turn.token.throwIfCancelled();
    images.add(
      SessionImagePart(
        file: WorkspaceFileRef(
          fileUuid: entry.fileUuid,
          path: entry.path,
          revision: entry.revision,
        ),
        mimeType: attachment.mimeType,
      ),
    );
  }
  ctx.turn.token.throwIfCancelled();
  return ToolExecutionOutcome.fromKernel(
    result,
    images: images,
    mapData: (data) => {
      ...data,
      if (images.isNotEmpty)
        'image_paths': images.map((image) => image.file.path.display).toList(),
      if (images.isNotEmpty && ctx.toolName == 'browser_vision')
        'screenshot_path': images.first.file.path.display,
      ...extraData,
    },
  );
}

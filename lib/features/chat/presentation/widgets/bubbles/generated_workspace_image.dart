// SPDX-License-Identifier: MIT
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image/image.dart' as img;

import '../../../../../core/errors/exceptions.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../core/async/bounded.dart';
import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/interaction_budgets.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/utils/markdown_normalizer.dart';
import '../../../../../core/utils/markdown_inline_link.dart';
import '../../../../../core/utils/markdown_plain_text.dart';
import '../../../../../l10n/app_localizations.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../workspace/domain/workspace_path.dart';
import '../../../../workspace/presentation/providers/workspace_browser_providers.dart';
import '../message_link_opener.dart';
import 'pixel_dissolve.dart';

part 'workspace_file_links.dart';

/// Where the app's own image tools save the pictures an answer may show.
///
/// Runtime `image_generate` delivers each picture to `/chat/images/` (its
/// tool result names that path), and every tool image the model may look at
/// again is also kept in `/chat/.images/` (named in `image_paths`). Both are
/// chat-workspace files only this app writes, never arbitrary remote images.
final _generatedImageFolders = [
  WorkspacePath.parse('/chat/images'),
  WorkspacePath.parse('/chat/.images'),
];
final _imageName = RegExp(r'\.(?:png|jpe?g|webp|gif)$', caseSensitive: false);

/// The chat-workspace image a link or image [destination] names, when it is
/// one the app's image tools saved; null for anything else.
WorkspacePath? generatedWorkspaceImagePath(String destination) {
  // Most links are web pages; only plausible paths reach the resolver.
  if (destination.contains(':') ||
      !destination.contains('images/') ||
      !_imageName.hasMatch(destination)) {
    return null;
  }
  final path = resolveWorkspaceMessageLink(destination);
  if (path == null || !_imageName.hasMatch(path.name)) return null;
  return _generatedImageFolders.any(
        (folder) => path.isWithin(folder) && path != folder,
      )
      ? path
      : null;
}

final _linkOrImage = RegExp(r'!?\[([^\[\]\n]*)\]\(\s*<?([^\s<>()]+)>?\s*\)');

/// [markdown] with standalone workspace paths made tappable and generated
/// image links shown as pictures, where the answer mentions them.
///
/// Models deliver an `image_generate` result as `[Your picture](/chat/…)`:
/// a link, which the chat showed as nothing but its label.
String inlineGeneratedWorkspaceImages(String markdown) {
  markdown = linkWorkspaceFileReferences(markdown);
  if (!markdown.contains('](')) return markdown;
  return replaceOutsideMarkdownCode(markdown, _linkOrImage, (match) {
    final destination = match[2]!;
    if (generatedWorkspaceImagePath(destination) == null) return match[0]!;
    return '![${match[1]}]($destination)';
  });
}

/// The description [markdown] gives the image at [destination], if any.
String? generatedWorkspaceImageLabel(String markdown, String destination) {
  for (final match in _linkOrImage.allMatches(markdown)) {
    if (match[2] != destination) continue;
    final label = markdownToPlainText(match[1]!).trim();
    if (label.isNotEmpty) return label;
  }
  return null;
}

/// A picture the app's image tools saved in this chat's workspace, shown
/// inline in the answer and opened in the workspace viewer when tapped.
class GeneratedWorkspaceImage extends ConsumerStatefulWidget {
  const GeneratedWorkspaceImage({
    super.key,
    required this.file,
    required this.label,
    required this.onOpen,
    this.handlesTap = true,
  });

  /// The image file, in its own chat's workspace.
  final WorkspaceLocation file;

  /// What the answer calls the picture; screen readers announce it.
  final String label;

  /// Opens the file in the workspace viewer.
  final VoidCallback onOpen;

  /// Whether a tap on the picture opens it. Inside a mobile selectable answer
  /// the surrounding raw-pointer tap targets own touches instead.
  final bool handlesTap;

  @override
  ConsumerState<GeneratedWorkspaceImage> createState() =>
      _GeneratedWorkspaceImageState();
}

typedef _Picture = ({Uint8List bytes, double? aspectRatio});

class _GeneratedWorkspaceImageState
    extends ConsumerState<GeneratedWorkspaceImage> {
  late Future<_Picture> _picture = _load();

  Future<_Picture> _load() async {
    final bytes = await bounded(
      ref.read(workspaceFileActionsProvider).read(widget.file),
      within: InteractionBudgets.storage,
      onTimeout: LogEvents.agentRuntimeWorkspacePreviewDegraded,
      fields: {'surface': LogValue.token('chat_inline_image')},
    );
    // The header gives the picture's shape before it decodes, so the bubble
    // takes its final size at once instead of jumping when pixels arrive.
    final info = img.findDecoderForData(bytes)?.startDecode(bytes);
    final ratio = info == null || info.width <= 0 || info.height <= 0
        ? null
        : info.width / info.height;
    return (bytes: bytes, aspectRatio: ratio);
  }

  @override
  void didUpdateWidget(covariant GeneratedWorkspaceImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file != widget.file) _picture = _load();
  }

  Widget _frame(Widget child) => DecoratedBox(
    position: DecorationPosition.foreground,
    decoration: BoxDecoration(
      borderRadius: AppRadius.rM,
      border: Border.all(color: context.chroma.borderSubtle),
    ),
    child: ClipRRect(borderRadius: AppRadius.rM, child: child),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final width = math.max(
      1.0,
      math.min(280.0, MediaQuery.sizeOf(context).width - 64),
    );
    final maxHeight = width * 8 / 7;
    final framed = FutureBuilder<_Picture>(
      future: _picture,
      builder: (context, snapshot) {
        final picture = snapshot.data;
        if (snapshot.hasError) {
          AppLogger.instance.event(
            LogEvents.chatImageRenderDegraded,
            fields: {
              'entityKind': LogValue.token('generated_workspace_image_load'),
              'errorRuntimeType': LogValue.errorType(snapshot.error),
              'errorCode': LogValue.errorCode(AppErrorCode.imageRenderFailed),
            },
            error: snapshot.error,
          );
          return _frame(_Unavailable(width: width));
        }
        if (picture == null) {
          return _frame(
            SizedBox.square(
              dimension: width,
              child: StripedImagePlaceholder(
                child: Text(
                  l10n.generatedImage,
                  style: AppTypography.mono.copyWith(
                    fontSize: 11,
                    color: context.chroma.textTertiary,
                  ),
                ),
              ),
            ),
          );
        }
        final ratio = picture.aspectRatio ?? 1;
        final height = math.min(width / ratio, maxHeight);
        return _frame(
          SizedBox(
            width: height * ratio,
            height: height,
            child: Image.memory(
              picture.bytes,
              fit: BoxFit.contain,
              cacheWidth: 800,
              gaplessPlayback: true,
              errorBuilder: (_, error, _) {
                AppLogger.instance.event(
                  LogEvents.chatImageRenderDegraded,
                  fields: {
                    'entityKind': LogValue.token(
                      'generated_workspace_image_decode',
                    ),
                    'errorRuntimeType': LogValue.errorType(error),
                    'errorCode': LogValue.errorCode(
                      AppErrorCode.imageRenderFailed,
                    ),
                  },
                  error: error,
                );
                return FittedBox(
                  fit: BoxFit.scaleDown,
                  child: _Unavailable(width: width),
                );
              },
            ),
          ),
        );
      },
    );
    return Semantics(
      container: true,
      image: true,
      button: true,
      label: widget.label,
      excludeSemantics: true,
      onTap: widget.onOpen,
      child: widget.handlesTap
          ? GestureDetector(
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onTap: widget.onOpen,
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: framed,
              ),
            )
          : framed,
    );
  }
}

class _Unavailable extends StatelessWidget {
  const _Unavailable({required this.width});

  final double width;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      width: width,
      padding: const EdgeInsets.all(AppSpacing.l),
      color: colorScheme.surfaceContainerHighest,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(AppIcons.brokenImage, color: colorScheme.error),
          const SizedBox(height: AppSpacing.s),
          Text(
            AppLocalizations.of(context)!.failedToLoadImage,
            textAlign: TextAlign.center,
            style: AppTypography.supporting.copyWith(color: colorScheme.error),
          ),
        ],
      ),
    );
  }
}

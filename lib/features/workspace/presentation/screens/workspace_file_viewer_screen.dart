// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../settings/presentation/widgets/download_location_controls.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/media_preview/media_preview_kind.dart';
import '../../../../shared/widgets/media_preview/media_preview_markdown_body.dart';
import '../../../../shared/widgets/media_preview/media_preview_pdf.dart';
import '../../../../shared/widgets/media_preview/media_preview_pdf_body.dart';
import '../../../../shared/widgets/media_preview/media_preview_pdfrx.dart';
import '../../../../shared/widgets/media_preview/media_preview_scaffold.dart';
import '../../../../shared/widgets/media_preview/media_preview_text.dart';
import '../../../../shared/widgets/media_preview/media_preview_text_body.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../data/file_preview_actions.dart';
import '../../domain/workspace_file_store.dart';
import '../providers/workspace_browser_providers.dart';
import '../widgets/csv_table_view.dart';

/// Opens [file] (optionally one past [revision]) in the in-app preview.
Future<void> openWorkspaceFile(
  BuildContext context,
  WorkspaceLocation file, {
  String? mimeType,
  int? revision,
  void Function(BuildContext context, String url)? onLinkTap,
}) {
  return Navigator.of(context).push<void>(
    platformPageRoute(
      builder: (_) => WorkspaceFileViewerScreen(
        file: file,
        mimeType: mimeType,
        revision: revision,
        onLinkTap: onLinkTap,
      ),
    ),
  );
}

/// Full-screen preview of one workspace file: Markdown rendered, CSV as a
/// table, text and code as text, PDFs and images as themselves. Anything
/// else offers the file to save or share.
class WorkspaceFileViewerScreen extends FileViewerScreen {
  /// Creates the workspace viewer.
  const WorkspaceFileViewerScreen({
    super.key,
    required this.file,
    super.mimeType,
    this.revision,
    super.onLinkTap,
  });

  /// The file to show, including its owning workspace.
  final WorkspaceLocation file;

  /// A past revision to show instead of the current bytes.
  final int? revision;

  @override
  String get name => file.path.name;

  @override
  String title(AppLocalizations l10n) =>
      revision == null ? name : l10n.runtimeHomeRevisionTitle(name, revision!);

  @override
  Future<Uint8List> load(WidgetRef ref) {
    final actions = ref.read(workspaceFileActionsProvider);
    return revision == null
        ? actions.read(file)
        : actions.readRevision(file, revision!);
  }
}

/// Opens an existing local attachment with the same preview and file actions.
class LocalFileViewerScreen extends FileViewerScreen {
  /// Creates a viewer without copying the attachment into a workspace.
  const LocalFileViewerScreen({
    super.key,
    required this.path,
    required this.name,
    super.mimeType,
  });

  /// The attachment's app-owned local source.
  final String path;

  @override
  final String name;

  @override
  String title(AppLocalizations l10n) => name;

  @override
  Future<Uint8List> load(WidgetRef ref) =>
      ref.read(filePreviewActionsProvider).readLocal(path);
}

/// A common viewer for one immutable file snapshot and its Save/Share actions.
/// Sources keep their workspace or attachment ownership outside the renderer.
abstract class FileViewerScreen extends ConsumerStatefulWidget {
  /// Creates the shared preview host.
  const FileViewerScreen({super.key, this.mimeType, this.onLinkTap});

  /// The declared media type, or null to infer it from the name.
  final String? mimeType;

  /// Link navigation using the source file's owning scope.
  final void Function(BuildContext context, String url)? onLinkTap;

  /// The file name used for preview classification and exported copies.
  String get name;

  /// The localized title, including a revision when applicable.
  String title(AppLocalizations l10n);

  /// Reads one snapshot through the source's authorized file access.
  Future<Uint8List> load(WidgetRef ref);

  @override
  ConsumerState<FileViewerScreen> createState() => _FileViewerScreenState();
}

class _FileViewerScreenState extends ConsumerState<FileViewerScreen> {
  late Future<Uint8List> _bytes = _load();

  Future<Uint8List> _load() => bounded(
    widget.load(ref),
    within: InteractionBudgets.network,
    onTimeout: LogEvents.agentRuntimeWorkspacePreviewDegraded,
  );

  String? _mimeType(Uint8List bytes) =>
      filePreviewMimeType(_name, widget.mimeType, headerBytes: bytes);

  String get _name => widget.name;

  bool _busy = false;

  Future<void> _transfer(Uint8List bytes, {required bool save}) async {
    if (_busy) return;
    final l10n = AppLocalizations.of(context)!;
    final actions = ref.read(filePreviewActionsProvider);
    final box = context.findRenderObject() as RenderBox?;
    final origin = box == null
        ? const Rect.fromLTWH(0, 0, 1, 1)
        : box.localToGlobal(Offset.zero) & box.size;
    setState(() => _busy = true);
    try {
      final saved = await bounded<String?>(
        () async {
          try {
            if (save) {
              return await actions.save(
                bytes: bytes,
                name: _name,
                mimeType: _mimeType(bytes),
                dialogTitle: l10n.saveToDevice,
              );
            }
            await actions.share(
              bytes: bytes,
              name: _name,
              mimeType: _mimeType(bytes),
              origin: origin,
            );
            return null;
            // log-hygiene: ignore DownloadDestinationService reports cancellation.
          } on DownloadCancelled {
            return null;
          } finally {
            // A timeout cannot cancel a native save or share sheet. Keep the
            // buttons disabled until that operation actually settles.
            if (mounted) setState(() => _busy = false);
          }
        }(),
        within: InteractionBudgets.longOperation,
        onTimeout: LogEvents.agentRuntimeWorkspaceFileActionFailed,
        fields: {'action': LogValue.token(save ? 'save' : 'share')},
      );
      if (!mounted || saved == null || !save) return;
      AppFeedback.success(
        context,
        (_mimeType(bytes)?.startsWith('image/') ?? false)
            ? l10n.imageSavedTo(saved)
            : l10n.fileSaved,
      );
    } catch (error) {
      if (error is DownloadCancelled) return;
      // bounded already logged the sanitized failure or unknown timeout.
      if (!mounted) return;
      if (save && showDownloadLocationError(context, ref, error)) return;
      final uncertain = filePreviewSaveOutcomeUnknown(error);
      if (error is TimeoutException) {
        AppFeedback.warning(
          context,
          save ? l10n.fileSaveUnconfirmed : l10n.hermesProblemTimedOut,
        );
      } else if (uncertain && save) {
        AppFeedback.warning(context, l10n.fileSaveUnconfirmed);
      } else {
        AppFeedback.error(
          context,
          save
              ? l10n.failedToSave(l10n.unknownError)
              : l10n.failedToShare(l10n.unknownError),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final name = _name;
    final title = widget.title(l10n);
    return FutureBuilder<Uint8List>(
      future: _bytes,
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        return MediaPreviewScaffold(
          title: title,
          canSave: bytes != null && !_busy,
          canShare: bytes != null && !_busy,
          onSave: bytes != null ? () => _transfer(bytes, save: true) : null,
          onShare: bytes != null ? () => _transfer(bytes, save: false) : null,
          body: switch (snapshot.connectionState) {
            ConnectionState.done when snapshot.hasError => _Unavailable(
              message: l10n.runtimeHomePreviewFailed,
              actionLabel: l10n.retry,
              onAction: () => setState(() => _bytes = _load()),
            ),
            ConnectionState.done when bytes != null => _PreviewBody(
              bytes: bytes,
              name: name,
              mimeType: _mimeType(bytes),
              onExport: () => _transfer(bytes, save: false),
              onLinkTap: widget.onLinkTap == null
                  ? null
                  : (url) => widget.onLinkTap!(context, url),
            ),
            _ => const Center(child: CircularProgressIndicator()),
          },
        );
      },
    );
  }
}

class _PreviewBody extends StatelessWidget {
  const _PreviewBody({
    required this.bytes,
    required this.name,
    required this.mimeType,
    required this.onExport,
    this.onLinkTap,
  });

  final Uint8List bytes;
  final String name;
  final String? mimeType;
  final VoidCallback onExport;
  final void Function(String url)? onLinkTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final fallback = _Unavailable(
      message: l10n.runtimeHomeNoPreview,
      actionLabel: l10n.share,
      onAction: onExport,
    );
    if (mimeType?.startsWith('image/') ?? false) {
      return InteractiveViewer(
        maxScale: 5,
        child: Center(
          child: Image.memory(
            bytes,
            fit: BoxFit.contain,
            semanticLabel: name,
            errorBuilder: (_, error, _) {
              AppLogger.instance.event(
                LogEvents.uiImageRenderDegraded,
                fields: {
                  'entityKind': LogValue.token('workspace_file_viewer_screen'),
                  'errorRuntimeType': LogValue.errorType(error),
                  'errorCode': LogValue.errorCode(
                    AppErrorCode.imageRenderFailed,
                  ),
                },
                error: error,
              );
              return fallback;
            },
          ),
        ),
      );
    }
    final kind = previewKindFor(
      mimeType: mimeType,
      fileName: name,
      sizeBytes: bytes.length,
    );
    switch (kind) {
      case MediaPreviewKind.markdown:
        final source = decodeMediaPreviewString(bytes);
        if (source == null) return fallback;
        // Prose keeps the transcript's reading width on wide windows.
        return Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: AppLayout.contentMax),
            child: MediaPreviewMarkdownBody(
              source: source,
              onLinkTap: onLinkTap,
            ),
          ),
        );
      case MediaPreviewKind.csv:
        final source = decodeMediaPreviewString(bytes);
        if (source == null) return fallback;
        final preview = parseDelimitedPreview(
          source,
          separator: name.toLowerCase().endsWith('.tsv') ? '\t' : ',',
        );
        if (preview.truncated) {
          const error = WorkspaceException(AppErrorCode.workspaceTooLarge);
          AppLogger.instance.event(
            LogEvents.agentRuntimeWorkspacePreviewDegraded,
            fields: {
              'reason': LogValue.token('csv_cell_limit'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(error.errorCode),
              'count': LogValue.count(preview.rows.length),
              'bytes': LogValue.count(bytes.length),
            },
          );
        }
        return CsvTableView(
          rows: preview.rows,
          truncated: preview.truncated,
          cellLimitReached: preview.cellLimitReached,
        );
      case MediaPreviewKind.text:
      case MediaPreviewKind.code:
      case MediaPreviewKind.json:
        final document = decodeMediaPreviewText(bytes, kind: kind);
        if (document == null) return fallback;
        return MediaPreviewTextBody(
          document: document,
          wrap: kind == MediaPreviewKind.text,
        );
      case MediaPreviewKind.pdf:
        // Keyed by the snapshot, so new bytes open a new document.
        return _PdfPreview(
          key: ObjectKey(bytes),
          bytes: bytes,
          fallback: fallback,
        );
      case MediaPreviewKind.archive:
      case MediaPreviewKind.video:
      case MediaPreviewKind.none:
        // The classifier also returns none for oversized known text. Bound
        // fallback sniffing before either UTF-8 decoding or line splitting.
        if (bytes.length > mediaPreviewTextMaximumBytes) {
          const error = WorkspaceException(AppErrorCode.workspaceTooLarge);
          AppLogger.instance.event(
            LogEvents.agentRuntimeWorkspacePreviewDegraded,
            fields: {
              'reason': LogValue.token('text_byte_limit'),
              'errorRuntimeType': LogValue.errorType(error),
              'bytes': LogValue.count(bytes.length),
              'errorCode': LogValue.errorCode(AppErrorCode.workspaceTooLarge),
            },
          );
          return fallback;
        }
        // Unknown text-ish files (no extension) still read as text.
        final text = utf8.decode(bytes, allowMalformed: true);
        if (bytes.isNotEmpty && !text.contains('\u0000')) {
          final document = decodeMediaPreviewText(bytes);
          if (document != null) {
            return MediaPreviewTextBody(document: document, wrap: true);
          }
        }
        return fallback;
    }
  }
}

/// Opens [bytes] with PDFium off the UI isolate and shows the pages, or
/// [fallback] when the document cannot be shown. The document lives exactly
/// as long as this widget.
class _PdfPreview extends StatefulWidget {
  const _PdfPreview({super.key, required this.bytes, required this.fallback});

  final Uint8List bytes;
  final Widget fallback;

  @override
  State<_PdfPreview> createState() => _PdfPreviewState();
}

class _PdfPreviewState extends State<_PdfPreview> {
  static const _engine = PdfrxMediaPreviewPdfEngine();

  MediaPreviewPdfDocument? _document;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  @override
  void dispose() {
    // Cancels any page still rendering; the native document goes with it.
    final document = _document;
    if (document != null) unawaited(document.dispose());
    super.dispose();
  }

  Future<void> _open() async {
    try {
      final document = await _engine.open(widget.bytes);
      if (!mounted) {
        // Closed while PDFium was still reading the page tree.
        unawaited(document.dispose());
        return;
      }
      setState(() => _document = document);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeWorkspacePreviewDegraded,
        fields: {
          'reason': LogValue.token(switch (error) {
            MediaPreviewPdfOpenException(:final reason) => reason.logToken,
            _ => 'unexpected',
          }),
          'kind': LogValue.token('pdf'),
          'errorRuntimeType': LogValue.errorType(
            error is MediaPreviewPdfOpenException
                ? error.cause ?? error
                : error,
          ),
          'errorCode': LogValue.errorCode(AppErrorCode.chatPreviewInvalid),
          'bytes': LogValue.count(widget.bytes.length),
        },
      );
      if (mounted) setState(() => _failed = true);
    }
  }

  void _pageFailed(int pageIndex, Object? error) {
    AppLogger.instance.event(
      LogEvents.agentRuntimeWorkspacePreviewDegraded,
      fields: {
        'reason': LogValue.token('page_unavailable'),
        'kind': LogValue.token('pdf'),
        'page': LogValue.count(pageIndex),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.chatPreviewInvalid),
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) return widget.fallback;
    final document = _document;
    if (document == null) {
      // The screen's own loading spinner, kept while PDFium reads the page
      // tree; reduced motion holds it as a static ring with the same meaning.
      return Center(
        child: CircularProgressIndicator(
          value: AppMotion.reduce(context) ? 0 : null,
        ),
      );
    }
    return MediaPreviewPdfBody(document: document, onPageFailed: _pageFailed);
  }
}

class _Unavailable extends StatelessWidget {
  const _Unavailable({
    required this.message,
    required this.actionLabel,
    required this.onAction,
  });

  final String message;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              AppIcons.insertDriveFile,
              size: 32,
              color: chroma.textTertiary,
            ),
            const SizedBox(height: AppSpacing.m),
            Text(
              message,
              textAlign: TextAlign.center,
              style: AppTypography.supporting.copyWith(
                color: chroma.textSecondary,
                fontSize: 14,
              ),
            ),
            const SizedBox(height: AppSpacing.m),
            CtaButton(
              label: actionLabel,
              variant: CtaVariant.secondary,
              onPressed: onAction,
            ),
          ],
        ),
      ),
    );
  }
}

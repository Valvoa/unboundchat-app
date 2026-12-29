// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show compute;

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/media_preview/media_preview_archive.dart';
import '../../../../shared/widgets/media_preview/media_preview_archive_body.dart';
import '../../../../shared/widgets/media_preview/media_preview_kind.dart';
import '../../../../shared/widgets/media_preview/media_preview_markdown_body.dart';
import '../../../../shared/widgets/media_preview/media_preview_pdf.dart';
import '../../../../shared/widgets/media_preview/media_preview_pdf_body.dart';
import '../../../../shared/widgets/media_preview/media_preview_pdfrx.dart';
import '../../../../shared/widgets/media_preview/media_preview_scaffold.dart';
import '../../../../shared/widgets/media_preview/media_preview_text.dart';
import '../../../../shared/widgets/media_preview/media_preview_text_body.dart';
import '../../../../shared/widgets/media_preview/media_preview_video.dart';
import '../../../../shared/widgets/media_preview/media_preview_video_body.dart';
import '../../../../shared/widgets/media_preview/media_preview_video_player.dart';
import '../../../hermes/hermes_media.dart';
import 'message_link_opener.dart';

/// Production entry point: untrusted directory parsing stays off the UI isolate.
Future<MediaPreviewArchiveListing?> loadHermesZipListing(
  Uint8List bytes,
) async {
  final logger = AppLogger.instance;
  final elapsed = Stopwatch()..start();
  logger.event(
    LogEvents.chatHermesPreviewStarted,
    fields: {'kind': LogValue.token('archive')},
  );
  try {
    final listing = await compute(readZipListing, bytes);
    if (listing == null) {
      logger.event(
        LogEvents.chatPreviewDegraded,
        fields: {
          'kind': LogValue.token('archive'),
          'errorRuntimeType': LogValue.errorType(const FormatException()),
          'errorCode': LogValue.errorCode(AppErrorCode.chatPreviewInvalid),
          'elapsed': LogValue.elapsed(elapsed.elapsed),
        },
      );
    } else {
      logger.event(
        LogEvents.chatHermesPreviewOk,
        fields: {
          'kind': LogValue.token('archive'),
          'count': LogValue.count(listing.totalEntries),
          'elapsed': LogValue.elapsed(elapsed.elapsed),
        },
      );
    }
    return listing;
  } catch (error) {
    logger.event(
      LogEvents.chatPreviewDegraded,
      fields: {
        'kind': LogValue.token('archive'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.chatPreviewInvalid),
        'elapsed': LogValue.elapsed(elapsed.elapsed),
      },
    );
    return null;
  }
}

/// Opens a decrypted PDF for the preview, or null when it cannot be shown.
///
/// PDFium reads the page tree on its own worker isolate; only the page count
/// and the failure category are logged, never a byte of the document.
Future<MediaPreviewPdfDocument?> openHermesPdfPreview(
  MediaPreviewPdfEngine engine,
  Uint8List bytes,
) async {
  final logger = AppLogger.instance;
  final elapsed = Stopwatch()..start();
  logger.event(
    LogEvents.chatHermesPreviewStarted,
    fields: {'kind': LogValue.token('pdf')},
  );
  try {
    final document = await engine.open(bytes);
    logger.event(
      LogEvents.chatHermesPreviewOk,
      fields: {
        'kind': LogValue.token('pdf'),
        'count': LogValue.count(document.pageCount),
        'elapsed': LogValue.elapsed(elapsed.elapsed),
      },
    );
    return document;
  } catch (error) {
    logger.event(
      LogEvents.chatPreviewDegraded,
      fields: {
        'kind': LogValue.token('pdf'),
        'reason': LogValue.token(switch (error) {
          MediaPreviewPdfOpenException(:final reason) => reason.logToken,
          _ => 'unexpected',
        }),
        'errorRuntimeType': LogValue.errorType(
          error is MediaPreviewPdfOpenException ? error.cause ?? error : error,
        ),
        'errorCode': LogValue.errorCode(AppErrorCode.chatPreviewInvalid),
        'elapsed': LogValue.elapsed(elapsed.elapsed),
      },
    );
    return null;
  }
}

/// Logs one PDF page the viewer could not draw.
void logHermesPdfPageFailed(int pageIndex, Object? error) {
  AppLogger.instance.event(
    LogEvents.chatPreviewDegraded,
    fields: {
      'kind': LogValue.token('pdf'),
      'reason': LogValue.token('page_unavailable'),
      'page': LogValue.count(pageIndex),
      'errorRuntimeType': LogValue.errorType(error),
      'errorCode': LogValue.errorCode(AppErrorCode.chatPreviewInvalid),
    },
  );
}

/// How a preview ended.
enum HermesMediaPreviewOutcome {
  /// The reader closed it, or acted on it from the app bar.
  closed,

  /// Nothing could be shown, or the reader asked for another app: the caller
  /// must run the hand-off it would have run without a preview at all.
  handOff,
}

/// The Hermes side of an in-app file preview.
///
/// Everything storage-shaped lives here — the vault read, the temporary-file
/// lease a video needs, the export actions — and everything presentation-
/// shaped lives in `lib/shared/widgets/media_preview/`, which takes bytes,
/// rows and a path and has never heard of Hermes.
class HermesMediaPreviewRoute extends StatefulWidget {
  const HermesMediaPreviewRoute({
    super.key,
    required this.asset,
    required this.vault,
    required this.kind,
    this.onSave,
    this.onShare,
    this.canSave = false,
    this.canShare = false,
    this.canOpenWith = false,
    this.videoHandleFactory = VideoPlayerPreviewHandle.new,
    this.pdfEngine = const PdfrxMediaPreviewPdfEngine(),
  });

  final HermesStoredMedia asset;
  final HermesMediaVaultPort vault;
  final MediaPreviewKind kind;

  /// The caller's existing export paths. They run after this route has popped,
  /// because an export treats "another route is on top" as not current.
  final VoidCallback? onSave;
  final VoidCallback? onShare;
  final bool canSave;
  final bool canShare;

  /// Whether the platform can offer the file to another app at all.
  final bool canOpenWith;

  /// Seams, so a widget test can drive the chrome without a platform channel.
  final MediaPreviewVideoHandleFactory videoHandleFactory;
  final MediaPreviewPdfEngine pdfEngine;

  static Route<HermesMediaPreviewOutcome> route({
    required BuildContext context,
    required HermesStoredMedia asset,
    required HermesMediaVaultPort vault,
    required MediaPreviewKind kind,
    VoidCallback? onSave,
    VoidCallback? onShare,
    bool canSave = false,
    bool canShare = false,
    bool canOpenWith = false,
    MediaPreviewVideoHandleFactory videoHandleFactory =
        VideoPlayerPreviewHandle.new,
    MediaPreviewPdfEngine pdfEngine = const PdfrxMediaPreviewPdfEngine(),
  }) {
    final duration = AppMotion.accessible(context, AppMotion.standard);
    return PageRouteBuilder<HermesMediaPreviewOutcome>(
      transitionDuration: duration,
      reverseTransitionDuration: duration,
      pageBuilder: (_, _, _) => HermesMediaPreviewRoute(
        asset: asset,
        vault: vault,
        kind: kind,
        onSave: onSave,
        onShare: onShare,
        canSave: canSave,
        canShare: canShare,
        canOpenWith: canOpenWith,
        videoHandleFactory: videoHandleFactory,
        pdfEngine: pdfEngine,
      ),
      transitionsBuilder: (_, animation, _, child) =>
          FadeTransition(opacity: animation, child: child),
    );
  }

  @override
  State<HermesMediaPreviewRoute> createState() =>
      _HermesMediaPreviewRouteState();
}

class _HermesMediaPreviewRouteState extends State<HermesMediaPreviewRoute> {
  /// The decoded body, once there is one. Exactly one of these is non-null.
  MediaPreviewTextDocument? _text;
  String? _markdown;
  MediaPreviewArchiveListing? _archive;
  MediaPreviewPdfDocument? _pdf;
  String? _videoPath;

  bool _failed = false;

  /// Completes the lease action, which is what actually deletes the temporary
  /// plaintext file a video was played from.
  Completer<void>? _released;

  @override
  void initState() {
    super.initState();
    if (widget.kind == MediaPreviewKind.video) {
      unawaited(_lease());
    } else {
      unawaited(_read());
    }
  }

  @override
  void dispose() {
    _release();
    // Cancels any page still rendering; the native document goes with it.
    final pdf = _pdf;
    if (pdf != null) unawaited(pdf.dispose());
    super.dispose();
  }

  void _release() {
    final released = _released;
    if (released != null && !released.isCompleted) released.complete();
  }

  Future<void> _read() async {
    final vault = widget.vault;
    try {
      // The vault decrypts off the UI isolate; only the finished plaintext
      // crosses back, and it is never written anywhere.
      final bytes = await vault.readVerifiedBytes(widget.asset.version);
      if (!mounted) return;
      await _decode(bytes);
      // log-hygiene: ignore the failure renders this route's localized
      // hermesMediaUnavailable body and its hand-off affordance
    } catch (error) {
      if (mounted) setState(() => _failed = true);
    }
  }

  Future<void> _decode(Uint8List bytes) async {
    switch (widget.kind) {
      case MediaPreviewKind.markdown:
        final source = decodeMediaPreviewString(bytes);
        setState(() {
          _markdown = source;
          _failed = source == null;
        });
      case MediaPreviewKind.text:
      case MediaPreviewKind.code:
      case MediaPreviewKind.json:
      case MediaPreviewKind.csv:
        final document = decodeMediaPreviewText(bytes, kind: widget.kind);
        setState(() {
          _text = document;
          _failed = document == null;
        });
      case MediaPreviewKind.archive:
        final listing = await loadHermesZipListing(bytes);
        if (!mounted) return;
        setState(() {
          _archive = listing;
          _failed = listing == null;
        });
      case MediaPreviewKind.pdf:
        final document = await openHermesPdfPreview(widget.pdfEngine, bytes);
        if (!mounted) {
          // Closed while PDFium was still reading the page tree.
          if (document != null) unawaited(document.dispose());
          return;
        }
        setState(() {
          _pdf = document;
          _failed = document == null;
        });
      case MediaPreviewKind.video:
      case MediaPreviewKind.none:
        setState(() => _failed = true);
    }
  }

  Future<void> _lease() async {
    final vault = widget.vault;
    final released = Completer<void>();
    _released = released;
    try {
      await vault.withTemporaryFile<void>(
        version: widget.asset.version,
        extension: 'video',
        onCancel: _handOff,
        action: (path) async {
          if (!mounted || released.isCompleted) return;
          setState(() => _videoPath = path);
          // The lease is the file's lifetime: it is held for exactly as long
          // as this route is open, and released on pop or dispose.
          await released.future;
        },
      );
      // log-hygiene: ignore the failure renders this route's localized
      // hermesMediaUnavailable body and its hand-off affordance
    } catch (error) {
      if (mounted) setState(() => _failed = true);
    }
  }

  /// Closes the preview and asks the caller for the old behaviour.
  void _handOff() {
    if (!mounted) return;
    _release();
    Navigator.of(context).pop(HermesMediaPreviewOutcome.handOff);
  }

  void _closeThen(VoidCallback action) {
    _release();
    Navigator.of(context).pop(HermesMediaPreviewOutcome.closed);
    action();
  }

  @override
  Widget build(BuildContext context) {
    final save = widget.onSave;
    final share = widget.onShare;
    return MediaPreviewScaffold(
      title: widget.asset.displayName,
      onOpenWith: widget.canOpenWith ? _handOff : null,
      onSave: save == null ? null : () => _closeThen(save),
      onShare: share == null ? null : () => _closeThen(share),
      canSave: widget.canSave,
      canShare: widget.canShare,
      body: _body(context),
    );
  }

  Widget _body(BuildContext context) {
    if (_failed) return _unavailable(context);
    if (_text case final document?) {
      return MediaPreviewTextBody(
        document: document,
        wrap: widget.kind == MediaPreviewKind.text,
      );
    }
    if (_markdown case final source?) {
      // The transcript's own link path, so a link in a Markdown file opens
      // exactly as the same link would inside a message.
      return MediaPreviewMarkdownBody(
        source: source,
        onLinkTap: openMessageLink,
      );
    }
    if (_archive case final listing?) {
      return MediaPreviewArchiveBody(listing: listing);
    }
    if (_pdf case final document?) {
      return MediaPreviewPdfBody(
        document: document,
        onPageFailed: logHermesPdfPageFailed,
        onUnavailable: () {
          if (mounted) setState(() => _failed = true);
        },
      );
    }
    if (_videoPath case final path?) {
      return MediaPreviewVideoBody(
        filePath: path,
        handleFactory: widget.videoHandleFactory,
        onUnavailable: () {
          if (mounted) setState(() => _failed = true);
        },
      );
    }
    return Center(
      child: SizedBox(
        width: 24,
        height: 24,
        child: CircularProgressIndicator(
          strokeWidth: 2,
          color: context.chroma.accent,
          // An indeterminate spinner is an unbounded ticker; reduced motion
          // keeps the same reserved space with a static ring.
          value: AppMotion.reduce(context) ? 0 : null,
        ),
      ),
    );
  }

  /// Nothing could be decoded. The reader is never left on an empty screen:
  /// the affordance here is exactly the hand-off a tap used to do.
  Widget _unavailable(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(AppIcons.insertDriveFile, color: context.chroma.textTertiary),
          const SizedBox(height: AppSpacing.s),
          Text(
            l10n.hermesMediaUnavailable,
            key: const ValueKey('hermes-media-preview-unavailable'),
            style: TextStyle(color: context.chroma.textSecondary),
          ),
          TextButton(
            key: const ValueKey('hermes-media-preview-hand-off'),
            style: TextButton.styleFrom(
              foregroundColor: context.chroma.accentInk,
              minimumSize: const Size(44, 44),
              visualDensity: VisualDensity.standard,
            ),
            onPressed: _handOff,
            child: Text(l10n.agentRunOpenFile),
          ),
        ],
      ),
    );
  }
}

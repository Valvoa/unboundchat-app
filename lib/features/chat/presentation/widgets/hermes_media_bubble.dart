// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../settings/presentation/widgets/download_location_controls.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../hermes/hermes_media_android_export_port.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/composer/media_file_card.dart';
import '../../../../shared/widgets/full_screen_image_view.dart';
import '../../../../shared/widgets/media_preview/media_preview_kind.dart';
import '../../../hermes/hermes_media.dart';
import '../../../hermes/hermes_messenger_provider.dart';
import 'hermes_media_playback.dart';
import 'chat_image_preview.dart';
import 'desktop_attachment_menu.dart';
import '../../data/desktop_attachment_actions.dart';
import '../../data/hermes_pending_media_action.dart';
import 'bubbles/text_bubble.dart';
import '../../../hermes/hermes_rich_message.dart';
import 'hermes_media_preview_route.dart';

/// Maximum logical height of an aspect-preserving inline image preview.
const double hermesMediaBubbleImageHeight = ChatImagePreview.maxHeight;

/// Maximum logical width of the preview and its bounded decode.
const double hermesMediaBubbleImageWidth = ChatImagePreview.maxWidth;

/// Largest received image that is decrypted and shown without being asked.
///
/// Above it the user still gets the explicit `Tap to view` button: an
/// automatic read is a decrypt plus a decode, and a transcript of 20 MiB
/// pictures would pay that on every scroll.
const int hermesMediaAutoShowMaximumBytes = 8 * 1024 * 1024;

/// How many thumbnails may decrypt at the same time across the transcript.
///
/// `ScrollablePositionedList` builds a cache extent beyond the viewport, so a
/// fast scroll mounts more bubbles than are visible; without this bound each
/// of them would start its own decrypt in the same frame.
const int hermesMediaAutoShowConcurrency = 2;

int _autoShowActive = 0;
final List<void Function()> _autoShowWaiting = <void Function()>[];

/// Takes one of the [hermesMediaAutoShowConcurrency] slots, or enqueues
/// [resume] to be called once a slot frees up.
bool _acquireAutoShowSlot(void Function() resume) {
  if (_autoShowActive < hermesMediaAutoShowConcurrency) {
    _autoShowActive++;
    return true;
  }
  if (!_autoShowWaiting.contains(resume)) _autoShowWaiting.add(resume);
  return false;
}

void _releaseAutoShowSlot() {
  _autoShowActive--;
  while (_autoShowActive < hermesMediaAutoShowConcurrency &&
      _autoShowWaiting.isNotEmpty) {
    _autoShowWaiting.removeAt(0)();
  }
}

/// One attachment projection, regardless of the number of receipt rows.
class HermesMediaBubble extends ConsumerStatefulWidget {
  const HermesMediaBubble({
    super.key,
    required this.localMessageId,
    this.exportScope,
    this.caption = '',
    this.sending = false,
    this.captionFormat = HermesTextFormat.plain,
    this.onHasMedia,
    this.onFirstPlay,
  });
  final int localMessageId;

  /// Whether the outbound recording is being sent.
  final bool sending;
  final HermesMediaExportScope? exportScope;

  /// Reports the asset this bubble played for the first time.
  ///
  /// The bubble already records the playback itself through
  /// [hermesMarkMediaPlayedProvider]; this stays an optional notification for
  /// a host that wants to know, and carries the identity because a message can
  /// resolve to more than one candidate asset.
  final ValueChanged<HermesMediaAssetVersion>? onFirstPlay;

  /// The message text that belongs under this picture, Telegram-style. The
  /// transcript hands it over instead of rendering a second text body, so
  /// exactly one widget owns the caption.
  final String caption;

  /// Authenticated format of the caption; plain text remains the default.
  final HermesTextFormat captionFormat;

  /// Reports whether this message actually carries an attachment.
  ///
  /// The answer only exists after the media stream resolves, and this is the
  /// one seam that tells the transcript — which has no media provider of its
  /// own — whether to keep the ordinary message chrome.
  final ValueChanged<bool>? onHasMedia;

  @override
  ConsumerState<HermesMediaBubble> createState() => _HermesMediaBubbleState();
}

class _HermesMediaBubbleState extends ConsumerState<HermesMediaBubble> {
  var _localExportScope = HermesMediaExportScope();
  HermesMediaExportScope get _exportScope =>
      widget.exportScope ?? _localExportScope;
  bool _busy = false;
  ImageProvider<Object>? _image;

  /// The unbounded provider under [_image]. The viewer zooms this one, so the
  /// thumbnail's decode bound does not make a 4x zoom a blur. Both providers
  /// share the same bytes; only the viewer's bitmap is full resolution, and it
  /// is evicted the moment the viewer closes.
  MemoryImage? _fullImage;
  HermesMediaAssetVersion? _imageVersion;
  bool _autoShowFailed = false;
  bool _autoShowScheduled = false;
  bool _holdsAutoShowSlot = false;
  (HermesStoredMedia, HermesMediaVaultPort)? _queuedAutoShow;
  bool? _reportedHasMedia;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.exportScope != null) return;
    if (ModalRoute.of(context)?.isCurrent == false) {
      _localExportScope.close();
    } else if (_localExportScope.isClosed) {
      _localExportScope = HermesMediaExportScope();
    }
  }

  @override
  void didUpdateWidget(HermesMediaBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.localMessageId != widget.localMessageId) {
      _localExportScope.close();
      _localExportScope = HermesMediaExportScope();
    }
  }

  @override
  void dispose() {
    _localExportScope.close();
    _autoShowWaiting.remove(_resumeAutoShow);
    if (_holdsAutoShowSlot) {
      _holdsAutoShowSlot = false;
      _releaseAutoShowSlot();
    }
    _image?.evict();
    _fullImage?.evict();
    super.dispose();
  }

  /// The export scope for work starting now, or null when none can be had.
  ///
  /// why: every route that can start an export — the long-press menu, the
  /// image viewer, the file preview — COVERS this chat first, and a cover
  /// closes the scope (here and in the chat screen) so work cannot start
  /// behind it. The owner reopens a fresh scope in `didChangeDependencies`,
  /// which only runs on the next frame, but the action runs in the same turn
  /// as the pop. Using the scope in hand would start save, share and
  /// "open with" on a closed scope, silently returning `cancelled`.
  ///
  /// The image viewer closes through `maybePop`, which pops a microtask later,
  /// so the cover itself can also still be up. Both settle within a frame or
  /// two; three bound the wait, and a scope still closed after that is not
  /// coming back.
  Future<HermesMediaExportScope?> _openExportScope() async {
    for (var frame = 0; ; frame++) {
      if (!mounted) return null;
      if (ModalRoute.of(context)?.isCurrent != false) {
        if (!_exportScope.isClosed) return _exportScope;
        // A scope this bubble owns can be reopened right here; the screen's
        // arrives with the screen's rebuild.
        if (widget.exportScope == null) {
          return _localExportScope = HermesMediaExportScope();
        }
      }
      if (frame == 3) return null;
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  Future<HermesMediaExportResult> _export(
    HermesStoredMedia asset,
    HermesMediaExportMode mode, {
    bool desktopSave = false,
    void Function(String)? onSaved,
  }) async {
    final picker = ref.read(hermesMediaPickerProvider);
    if (_busy || picker == null) return HermesMediaExportResult.cancelled;
    setState(() => _busy = true);
    final scope = await _openExportScope();
    if (scope == null) {
      // Not a cancellation: the reader is looking at this chat and asked for
      // the file, so an export that cannot start is a failure they must see.
      if (mounted) {
        setState(() => _busy = false);
        if (desktopSave) throw const DesktopAttachmentSaveUnconfirmed();
        if (mode != HermesMediaExportMode.view) {
          AppFeedback.error(
            context,
            AppLocalizations.of(context)!.fileSaveUnconfirmed,
          );
        }
      }
      return HermesMediaExportResult.unconfirmed;
    }
    final messageId = widget.localMessageId;
    bool current() =>
        mounted &&
        widget.localMessageId == messageId &&
        !scope.isClosed &&
        identical(scope, _exportScope) &&
        ModalRoute.of(context)?.isCurrent != false &&
        identical(ref.read(hermesMediaPickerProvider), picker);
    try {
      final result = await picker.export(
        asset: asset,
        mode: mode,
        isCurrent: current,
        scope: scope,
        promptIfUnconfigured: desktopSave,
        onSaved: onSaved,
      );
      if (!mounted || !current()) {
        return desktopSave ? HermesMediaExportResult.cancelled : result;
      }
      final l10n = AppLocalizations.of(context)!;
      // A hand-off to another app reports nothing here: its own outcome is the
      // menu the caller falls back to, and the save copy would be wrong for it.
      if (result == HermesMediaExportResult.saved && !desktopSave) {
        AppFeedback.success(
          context,
          l10n.fileSaved,
          placement: mode == HermesMediaExportMode.view
              ? ToastPlacement.normal
              : ToastPlacement.aboveComposer,
        );
      } else if (result == HermesMediaExportResult.unconfirmed &&
          !desktopSave &&
          mode != HermesMediaExportMode.view) {
        AppFeedback.error(context, l10n.fileSaveUnconfirmed);
      }
      return result;
    } catch (error) {
      if (desktopSave) rethrow;
      if (mounted && current() && mode != HermesMediaExportMode.view) {
        if (showDownloadLocationError(context, ref, error)) {
          return HermesMediaExportResult.unconfirmed;
        }
        AppFeedback.error(
          context,
          AppLocalizations.of(context)!.fileSaveUnconfirmed,
        );
      }
      return HermesMediaExportResult.unconfirmed;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String?> _saveDesktop(HermesStoredMedia asset) async {
    String? savedPath;
    final result = await _export(
      asset,
      HermesMediaExportMode.save,
      desktopSave: true,
      onSaved: (path) => savedPath = path,
    );
    if (result == HermesMediaExportResult.cancelled) return null;
    if (result != HermesMediaExportResult.saved || savedPath == null) {
      throw const DesktopAttachmentSaveUnconfirmed();
    }
    return savedPath;
  }

  Widget _desktopMenu(HermesStoredMedia asset, Widget child) =>
      DesktopAttachmentMenu(
        enabled: !_busy && ref.watch(hermesMediaPickerProvider) != null,
        onSave: () => _saveDesktop(asset),
        onOpen: (position) => asset.kind == HermesMediaKind.image
            ? _openViewer(asset)
            : _openFile(asset, position),
        readImage: asset.kind == HermesMediaKind.image
            ? () => ref
                  .read(hermesMediaVaultProvider)!
                  .readVerifiedBytes(asset.version)
            : null,
        child: child,
      );

  Future<void> _showImage(
    HermesStoredMedia asset,
    HermesMediaVaultPort vault, {
    bool quiet = false,
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _autoShowFailed = false;
    });
    try {
      // The vault decrypts off the UI isolate; only the finished plaintext
      // crosses back, so a full-size asset cannot block frames here.
      final bytes = await vault.readVerifiedBytes(asset.version);
      if (!mounted || !identical(ref.read(hermesMediaVaultProvider), vault)) {
        return;
      }
      await _image?.evict();
      await _fullImage?.evict();
      if (!mounted || !identical(ref.read(hermesMediaVaultProvider), vault)) {
        return;
      }
      // Retain the bounded provider so eviction still belongs to this bubble.
      final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
      final full = MemoryImage(bytes);
      setState(() {
        _fullImage = full;
        _image = ChatImagePreview.boundedProvider(full, devicePixelRatio);
        _imageVersion = asset.version;
      });
    } catch (error) {
      if (!mounted) return;
      // An automatic read must never toast: a scroll past ten damaged assets
      // would be ten snackbars. It reports inline, in the box it reserved.
      if (quiet) {
        setState(() => _autoShowFailed = true);
      } else {
        AppFeedback.error(
          context,
          AppLocalizations.of(context)!.hermesMediaUnavailable,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Whether this asset should appear without being asked for.
  bool _wantsAutoShow(HermesStoredMedia asset) =>
      asset.kind == HermesMediaKind.image &&
      asset.state == HermesMediaAssetState.ready &&
      !_autoShowFailed &&
      _imageVersion != asset.version &&
      // The route the bubble sits on must be the visible one; the transcript
      // itself builds only the items the list needs, so "mounted and on the
      // current route" is this surface's visibility signal.
      ModalRoute.of(context)?.isCurrent != false &&
      // Outbound plaintext came from this device a moment ago, so its size is
      // not a reason to make the sender tap their own picture.
      (asset.direction == HermesMessageDirection.outbound ||
          (asset.size != null &&
              asset.size! <= hermesMediaAutoShowMaximumBytes));

  void _scheduleAutoShow(HermesStoredMedia asset, HermesMediaVaultPort vault) {
    if (_autoShowScheduled || _busy || _queuedAutoShow != null) return;
    _autoShowScheduled = true;
    // `build` is the trigger, so the read may not start inside it.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _autoShowScheduled = false;
      if (!mounted || !_wantsAutoShow(asset)) return;
      _startAutoShow(asset, vault);
    });
  }

  void _startAutoShow(HermesStoredMedia asset, HermesMediaVaultPort vault) {
    if (_busy || _holdsAutoShowSlot) return;
    if (!_acquireAutoShowSlot(_resumeAutoShow)) {
      _queuedAutoShow = (asset, vault);
      return;
    }
    _holdsAutoShowSlot = true;
    unawaited(
      _showImage(asset, vault, quiet: true).whenComplete(() {
        if (!_holdsAutoShowSlot) return;
        _holdsAutoShowSlot = false;
        _releaseAutoShowSlot();
      }),
    );
  }

  void _resumeAutoShow() {
    final queued = _queuedAutoShow;
    _queuedAutoShow = null;
    if (queued == null || !mounted || !_wantsAutoShow(queued.$1)) return;
    _startAutoShow(queued.$1, queued.$2);
  }

  Future<void> _openViewer(HermesStoredMedia asset) async {
    final full = _fullImage;
    if (full == null) return;
    final picker = ref.read(hermesMediaPickerProvider);
    // The export's own staleness contract treats "another route is on top" as
    // not current, so a save started from the viewer would finish without
    // telling anyone. Closing first keeps the confirmation visible.
    void exportFromViewer(HermesMediaExportMode mode) {
      Navigator.of(context).maybePop();
      unawaited(_export(asset, mode));
    }

    await Navigator.of(context).push(
      FullScreenImageView.route(
        context: context,
        image: full,
        onImageError: (error, stack) {
          AppLogger.instance.event(
            LogEvents.uiImageRenderDegraded,
            fields: {
              'entityKind': LogValue.token('full_screen_image_view'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.imageRenderFailed),
            },
            error: error,
          );
        },
        semanticLabel: asset.displayName,
        onSave: picker == null
            ? null
            : () => exportFromViewer(HermesMediaExportMode.save),
        onShare: picker == null
            ? null
            : () => exportFromViewer(HermesMediaExportMode.share),
        canSave: picker?.canSave ?? false,
        canShare: picker?.canShare ?? false,
      ),
    );
    // The viewer decoded a second, unbounded bitmap from the same bytes; drop
    // it as soon as it closes so only the bounded thumbnail stays resident.
    await full.evict();
  }

  /// Opens a tapped file the best way this app can.
  ///
  /// An in-app preview whenever there is a body for the type and the file is
  /// small enough for one; otherwise, and whenever the preview itself cannot
  /// decode what it was given, exactly the behaviour that shipped before it
  /// existed. A long press keeps going straight to the menu.
  Future<void> _openFile(HermesStoredMedia asset, Offset position) async {
    final vault = ref.read(hermesMediaVaultProvider);
    final kind = vault == null
        ? MediaPreviewKind.none
        : previewKindFor(
            mimeType: asset.mimeType,
            fileName: asset.displayName,
            sizeBytes: asset.size,
          );
    if (kind == MediaPreviewKind.none || vault == null) {
      await _handOffFile(asset, position);
      return;
    }
    final outcome = await _openPreview(asset, vault, kind);
    if (!mounted) return;
    if (outcome == HermesMediaPreviewOutcome.handOff) {
      await _handOffFile(asset, position);
    }
  }

  Future<HermesMediaPreviewOutcome?> _openPreview(
    HermesStoredMedia asset,
    HermesMediaVaultPort vault,
    MediaPreviewKind kind,
  ) {
    final picker = ref.read(hermesMediaPickerProvider);
    // The export's own staleness contract treats "another route is on top" as
    // not current, so a save started from the preview would finish without
    // telling anyone. The route closes first, exactly as the image viewer does.
    void exportFromPreview(HermesMediaExportMode mode) =>
        unawaited(_export(asset, mode));

    return Navigator.of(context).push(
      HermesMediaPreviewRoute.route(
        context: context,
        asset: asset,
        vault: vault,
        kind: kind,
        onSave: picker == null
            ? null
            : () => exportFromPreview(HermesMediaExportMode.save),
        onShare: picker == null
            ? null
            : () => exportFromPreview(HermesMediaExportMode.share),
        canSave: picker?.canSave ?? false,
        canShare: picker?.canShare ?? false,
        // Android is the only platform with a read-only hand-off to another
        // app; everywhere else the same control would always end in the menu.
        canOpenWith: Theme.of(context).platform == TargetPlatform.android,
      ),
    );
  }

  /// Offers a tapped file to another app, read-only, without saving it first.
  ///
  /// Nothing is written outside the vault: the platform is handed a revocable
  /// look at the decrypted copy. Where that cannot happen — no app claims the
  /// type, or a platform with no such hand-off at all — the tap falls back to
  /// the same menu the long press opens, at the same place.
  Future<void> _handOffFile(HermesStoredMedia asset, Offset position) async {
    final result = await _export(asset, HermesMediaExportMode.view);
    if (!mounted) return;
    if (result == HermesMediaExportResult.noHandler ||
        result == HermesMediaExportResult.unconfirmed) {
      await _showMediaMenu(asset, position);
    }
  }

  Future<void> _showMediaMenu(HermesStoredMedia asset, Offset position) async {
    final picker = ref.read(hermesMediaPickerProvider);
    if (picker == null || _busy) return;
    final l10n = AppLocalizations.of(context)!;
    final colors = Theme.of(context).colorScheme;
    final choice = await showAppMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx + 1,
        position.dy + 1,
      ),
      items: [
        PopupMenuItem(
          value: 'save',
          enabled: picker.canSave,
          child: Row(
            children: [
              Icon(AppIcons.saveAlt, size: 20, color: colors.primary),
              const SizedBox(width: AppSpacing.m),
              Text(l10n.saveToDevice),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'share',
          enabled: picker.canShare,
          child: Row(
            children: [
              Icon(AppIcons.share, size: 20, color: colors.primary),
              const SizedBox(width: AppSpacing.m),
              Text(l10n.share),
            ],
          ),
        ),
      ],
    );
    if (!mounted || choice == null) return;
    await _export(
      asset,
      choice == 'share'
          ? HermesMediaExportMode.share
          : HermesMediaExportMode.save,
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(hermesMediaVaultProvider, (previous, next) {
      if (!identical(previous, next)) {
        // A vault (and therefore account) swap must leave no plaintext from
        // the old one addressable, and must let the new one try again.
        _image?.evict();
        _fullImage?.evict();
        _image = null;
        _fullImage = null;
        _imageVersion = null;
        _autoShowFailed = false;
      }
    });
    final media = ref.watch(hermesMessageMediaProvider(widget.localMessageId));
    final asset = media.asData?.value;
    _reportHasMedia(asset != null);
    if (asset == null) return const SizedBox.shrink();
    final vault = ref.watch(hermesMediaVaultProvider);
    final picker = ref.watch(hermesMediaPickerProvider);
    final l10n = AppLocalizations.of(context)!;
    final ready = asset.state == HermesMediaAssetState.ready && vault != null;
    final isImage = asset.kind == HermesMediaKind.image;
    // A recording is a thing you listen to, not a file you are handed: it
    // renders as the player alone, with no name and no buttons around it.
    final isPlayable =
        asset.kind == HermesMediaKind.audio ||
        asset.kind == HermesMediaKind.voice;
    if (ready && isImage && _wantsAutoShow(asset)) {
      _scheduleAutoShow(asset, vault);
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.s),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!ready) Text(l10n.hermesMediaUnavailable),
          if (ready && isImage)
            _desktopMenu(asset, _imageArea(context, asset, vault, l10n)),
          // Every kind now carries its own actions: tap and long press on the
          // thing itself, exactly as the picture already did. No kind keeps a
          // loose row of text buttons under it.
          if (ready && isPlayable)
            GestureDetector(
              key: ValueKey('hermes-media-playback-${widget.localMessageId}'),
              onLongPressStart: picker == null
                  ? null
                  : (details) => unawaited(
                      _showMediaMenu(asset, details.globalPosition),
                    ),
              child: HermesMediaPlayback(
                key: ValueKey(asset.version),
                asset: asset,
                vault: vault,
                sending: widget.sending,
                unplayed: !asset.played,
                onFirstPlay: _handleFirstPlay,
              ),
            ),
          if (ready && !isImage && !isPlayable)
            _desktopMenu(
              asset,
              MediaFileCard(
                key: ValueKey('hermes-media-file-${widget.localMessageId}'),
                name: asset.displayName,
                icon: iconForMediaFile(
                  mimeType: asset.mimeType,
                  fileName: asset.displayName,
                ),
                sizeBytes: asset.size,
                enabled: !_busy,
                onTap: picker == null
                    ? null
                    : (position) => unawaited(_openFile(asset, position)),
                onLongPress: picker == null
                    ? null
                    : (position) => unawaited(_showMediaMenu(asset, position)),
              ),
            ),
          // The message text reads as this picture's comment, so it is part of
          // the media bubble and the transcript renders no second text body.
          if (widget.caption.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.s),
              child: widget.captionFormat == HermesTextFormat.markdown
                  ? TextBubble.content(
                      key: ValueKey(
                        'hermes-media-caption-${widget.localMessageId}',
                      ),
                      content: widget.caption,
                      isUser: false,
                      selectionOwnedByAncestor: true,
                      richContentPolicy: MessageTextRichContentPolicy.textOnly,
                      surfaceRole: MessageTextSurfaceRole.standard,
                    )
                  : Text(
                      widget.caption,
                      key: ValueKey(
                        'hermes-media-caption-${widget.localMessageId}',
                      ),
                      style: TextStyle(
                        fontSize: 15,
                        height: 1.55,
                        color: context.chroma.textPrimary,
                      ),
                    ),
            ),
        ],
      ),
    );
  }

  /// Records the first playback and tells any interested host about it.
  ///
  /// The write is fire-and-forget on purpose: the marker is a reading aid, and
  /// a reader who just tapped Play must not wait on SQL for the dot to go. A
  /// failure is logged and self-corrects — the dot simply survives until the
  /// next successful play.
  void _handleFirstPlay(HermesMediaAssetVersion version) {
    widget.onFirstPlay?.call(version);
    final mark = ref.read(hermesMarkMediaPlayedProvider);
    runDetachedAction(
      event: LogEvents.storageHermesMediaDegraded,
      action: () => mark(version),
    );
  }

  void _reportHasMedia(bool hasMedia) {
    if (_reportedHasMedia == hasMedia) return;
    _reportedHasMedia = hasMedia;
    final report = widget.onHasMedia;
    if (report == null) return;
    // The answer arrives during a build of the transcript's own subtree, so
    // it cannot be delivered until that frame is finished.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) report(hasMedia);
    });
  }

  Widget _imageArea(
    BuildContext context,
    HermesStoredMedia asset,
    HermesMediaVaultPort vault,
    AppLocalizations l10n,
  ) => LayoutBuilder(
    builder: (context, constraints) {
      final width = math.min(
        constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : hermesMediaBubbleImageWidth,
        hermesMediaBubbleImageWidth,
      );
      if (_image != null && _imageVersion == asset.version) {
        return Semantics(
          button: true,
          label: asset.displayName,
          excludeSemantics: true,
          child: GestureDetector(
            key: ValueKey('hermes-media-image-${widget.localMessageId}'),
            onTap: () => unawaited(_openViewer(asset)),
            onLongPressStart: (details) =>
                unawaited(_showMediaMenu(asset, details.globalPosition)),
            child: ChatImagePreview(
              provider: _image!,
              cacheKey: asset.version,
              placeholder: _reservedBox(
                context,
                width,
                const SizedBox.shrink(),
              ),
              errorBuilder: (_, error, _) {
                AppLogger.instance.event(
                  LogEvents.chatImageRenderDegraded,
                  fields: {
                    'entityKind': LogValue.token('hermes_media_bubble'),
                    'errorRuntimeType': LogValue.errorType(error),
                    'errorCode': LogValue.errorCode(
                      AppErrorCode.imageRenderFailed,
                    ),
                  },
                  error: error,
                );
                return _reservedBox(
                  context,
                  width,
                  Text(l10n.failedToLoadImage),
                );
              },
            ),
          ),
        );
      }
      if (_autoShowFailed) {
        return Semantics(
          button: true,
          label: '${l10n.failedToLoadImage}. ${l10n.tapToView}',
          excludeSemantics: true,
          child: GestureDetector(
            key: ValueKey('hermes-media-retry-${widget.localMessageId}'),
            onTap: _busy ? null : () => unawaited(_showImage(asset, vault)),
            child: _reservedBox(
              context,
              width,
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    AppIcons.brokenImage,
                    color: context.chroma.textTertiary,
                  ),
                  const SizedBox(height: AppSpacing.s),
                  Text(
                    l10n.failedToLoadImage,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: context.chroma.textSecondary),
                  ),
                  Text(
                    l10n.tapToView,
                    style: TextStyle(
                      fontSize: 12,
                      color: context.chroma.accentInk,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      }
      if (_wantsAutoShow(asset)) {
        return _reservedBox(
          context,
          width,
          SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: context.chroma.accent,
              // An indeterminate spinner is an unbounded ticker. Reduced
              // motion keeps the same reserved box and the same meaning with
              // a static ring, and never starts one.
              value: AppMotion.reduce(context) ? 0 : null,
            ),
          ),
        );
      }
      return TextButton(
        style: TextButton.styleFrom(
          foregroundColor: context.chroma.accentInk,
          minimumSize: const Size(44, 44),
          visualDensity: VisualDensity.standard,
        ),
        onPressed: _busy ? null : () => _showImage(asset, vault),
        child: Text(l10n.tapToView),
      );
    },
  );

  /// A stable 4:3 reserve while bytes decrypt and the first frame resolves.
  Widget _reservedBox(BuildContext context, double width, Widget child) =>
      Container(
        width: width,
        height: width * 3 / 4,
        alignment: Alignment.center,
        padding: const EdgeInsets.all(AppSpacing.m),
        decoration: BoxDecoration(
          color: context.chroma.surfaceRaised,
          borderRadius: AppRadius.rM,
        ),
        child: child,
      );
}

/// A blocked file stays visible before its message joins the safe event prefix.
class HermesPendingMedia extends ConsumerStatefulWidget {
  const HermesPendingMedia({super.key, required this.conversationId});
  final int conversationId;
  @override
  ConsumerState<HermesPendingMedia> createState() => _HermesPendingMediaState();
}

class _HermesPendingMediaState extends ConsumerState<HermesPendingMedia>
    with WidgetsBindingObserver {
  Completer<void>? _actionWait;
  Object? _reportedRoute;
  int _recipientEpoch = 0;
  ProviderSubscription<LocalDataIdentity>? _identitySubscription;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _identitySubscription = ref.listenManual(localDataIdentityProvider, (
      previous,
      next,
    ) {
      if (previous != next) _recipientEpoch++;
    });
  }

  @override
  void didUpdateWidget(covariant HermesPendingMedia oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.conversationId != widget.conversationId) {
      _recipientEpoch++;
      _retireAction();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _recipientEpoch++;
  }

  @override
  void dispose() {
    _recipientEpoch++;
    _retireAction();
    WidgetsBinding.instance.removeObserver(this);
    _identitySubscription?.close();
    super.dispose();
  }

  void _retireAction() {
    final wait = _actionWait;
    _actionWait = null;
    if (wait != null && !wait.isCompleted) wait.complete();
  }

  Future<void> _act(HermesPendingMediaFile file, bool decline) async {
    if (_actionWait != null) return;
    final action = ref.read(hermesPendingMediaActionProvider);
    final conversationId = widget.conversationId;
    final identity = ref.read(localDataIdentityProvider);
    final epoch = _recipientEpoch;
    final root = Navigator.of(context, rootNavigator: true);
    final routes = <ModalRoute<dynamic>>[];
    final navigators = <NavigatorState?>[];
    var route = ModalRoute.of(context);
    while (route != null && !routes.contains(route)) {
      routes.add(route);
      final navigator = route.navigator;
      navigators.add(navigator);
      if (identical(navigator, root) || navigator == null) break;
      route = ModalRoute.of(navigator.context);
    }
    var lost = false;
    var finished = false;
    bool current() {
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (finished ||
          lost ||
          !mounted ||
          _recipientEpoch != epoch ||
          widget.conversationId != conversationId ||
          ref.read(localDataIdentityProvider) != identity ||
          (lifecycle != null && lifecycle != AppLifecycleState.resumed) ||
          routes.isEmpty ||
          !identical(routes.last.navigator, root) ||
          !identical(ModalRoute.of(context), routes.first)) {
        lost = true;
        return false;
      }
      for (var index = 0; index < routes.length; index++) {
        final parent = routes[index];
        if (!parent.isActive ||
            !parent.isCurrent ||
            !identical(parent.navigator, navigators[index]) ||
            parent.navigator?.mounted != true) {
          lost = true;
          return false;
        }
      }
      return true;
    }

    // Latch rendered foreign coverage across a later return. This local callback
    // schedules no frames and does not observe push/pop entirely between frames;
    // every async admission still checks the full captured lineage itself.
    void observeRenderedCoverage(Duration _) {
      if (finished || !current()) return;
      WidgetsBinding.instance.addPostFrameCallback(observeRenderedCoverage);
    }

    if (!current()) return;
    final wait = Completer<void>();
    setState(() => _actionWait = wait);
    WidgetsBinding.instance.addPostFrameCallback(observeRenderedCoverage);
    final fields = {
      'operation': LogValue.token(
        decline ? 'pending_media_skip' : 'pending_media_retry',
      ),
      'receiptId': LogValue.ref(LogRef.rowId(file.receiptId)),
    };
    unawaited(
      observeHermesPendingMediaAction(
        wait,
        () => action(file, decline, callerIsCurrent: current),
        fields,
      ),
    );
    try {
      await bounded(
        wait.future,
        within: InteractionBudgets.network,
        onTimeout: LogEvents.storageHermesMediaDegraded,
        fields: fields,
      );
    } catch (error) {
      if (error is! AsyncOperationCancelledException && mounted && current()) {
        AppFeedback.error(
          context,
          AppLocalizations.of(context)!.hermesMediaUnavailable,
        );
      }
    } finally {
      finished = true;
      if (!wait.isCompleted) wait.complete();
      if (mounted && identical(_actionWait, wait)) {
        setState(() => _actionWait = null);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final pending = ref
        .watch(hermesPendingMediaProvider(widget.conversationId))
        .asData
        ?.value;
    final first = pending?.firstOrNull;
    // A local recording already has a player in the transcript. Its receipt
    // only needs a second surface when the existing liveness flow needs help.
    final normalOwnVoice =
        first != null &&
        first.asset.kind == HermesMediaKind.voice &&
        first.asset.direction == HermesMessageDirection.outbound &&
        (first.transferring || first.settling);
    final visible = first != null && !normalOwnVoice;
    final route = (
      widget.conversationId,
      first?.receiptId,
      first?.transferFence,
      first?.transferring,
      first?.settling,
      first?.asset.kind,
      first?.asset.direction,
    );
    if (_reportedRoute != route) {
      _reportedRoute = route;
      AppLogger.instance.event(
        LogEvents.uiHermesMediaPendingObserved,
        releaseVisible: true,
        fields: {
          'conversationId': LogValue.ref(LogRef.rowId(widget.conversationId)),
          'receiptId': LogValue.ref(LogRef.rowId(first?.receiptId)),
          'route': LogValue.token(
            first == null
                ? 'none'
                : first.asset.kind == HermesMediaKind.voice
                ? 'voice_receipt'
                : 'file_receipt',
          ),
          'state': LogValue.token(
            first == null
                ? 'absent'
                : first.transferring
                ? 'transferring'
                : first.settling
                ? 'settling'
                : 'waiting',
          ),
          'visible': LogValue.flag(visible),
          if (first != null) 'direction': LogValue.name(first.asset.direction),
        },
      );
    }
    if (first == null || !visible) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    // Only the first obligation can unblock the contiguous prefix.
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.s),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // Sender echoes briefly own an unbound receipt while their existing
          // voice bubble is already visible. Recordings have no file-name
          // plate here, just as they have none in the transcript player.
          if (first.asset.kind != HermesMediaKind.voice)
            Text(first.asset.displayName, softWrap: true),
          Text(first.transferring ? l10n.loading : l10n.hermesMediaUnavailable),
          Wrap(
            spacing: AppSpacing.s,
            children: [
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: context.chroma.accentInk,
                  minimumSize: const Size(44, 44),
                  visualDensity: VisualDensity.standard,
                ),
                onPressed: _actionWait != null || first.transferring
                    ? null
                    : () => _act(first, false),
                child: Text(l10n.retry),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: context.chroma.accentInk,
                  minimumSize: const Size(44, 44),
                  visualDensity: VisualDensity.standard,
                ),
                onPressed: _actionWait != null ? null : () => _act(first, true),
                child: Text(l10n.hermesSkipFile),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/lock_overlay.dart';
import '../../../settings/presentation/widgets/download_location_controls.dart';
import '../../../workspace/data/file_preview_actions.dart';
import '../../data/desktop_attachment_actions.dart';

/// The approved desktop menu surrounds the real attachment, leaving mobile
/// gestures and the attachment's primary action with their existing owners.
class DesktopAttachmentMenu extends ConsumerStatefulWidget {
  const DesktopAttachmentMenu({
    super.key,
    required this.child,
    required this.onSave,
    required this.onOpen,
    this.readImage,
    this.enabled = true,
    this.childOwnsFocus = false,
  });

  final Widget child;
  final Future<String?> Function() onSave;
  final FutureOr<void> Function(Offset position) onOpen;
  final Future<Uint8List> Function()? readImage;
  final bool enabled;
  final bool childOwnsFocus;

  @override
  ConsumerState<DesktopAttachmentMenu> createState() =>
      _DesktopAttachmentMenuState();
}

class _DesktopAttachmentMenuState extends ConsumerState<DesktopAttachmentMenu> {
  final _focus = FocusNode(debugLabel: 'desktop attachment');
  final _anchor = GlobalKey();
  bool _keyboardOrigin = false;
  bool _menuOpen = false;

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  Future<void> _menu(Offset position, {bool keyboard = false}) async {
    if (_menuOpen || !widget.enabled) return;
    _menuOpen = true;
    setState(() => _keyboardOrigin = keyboard);
    final l10n = AppLocalizations.of(context)!;
    final actions = ref.read(desktopAttachmentActionsProvider);
    final inputIsCurrent = LockOverlay.captureInputAdmission(context);
    var saving = false;
    try {
      final choice = await actions.observe(
        'menu',
        () => showAppMenu<String>(
          context: context,
          position: RelativeRect.fromLTRB(
            position.dx,
            position.dy,
            position.dx + 1,
            position.dy + 1,
          ),
          items: [
            _item('save', AppIcons.download, l10n.attachmentSaveAs),
            if (widget.readImage != null)
              _item('copy', AppIcons.copy, l10n.copyImage),
            _item('open', AppIcons.openInNew, l10n.attachmentOpen),
          ],
        ),
      );
      bool current() =>
          mounted &&
          inputIsCurrent() &&
          ModalRoute.of(context)?.isCurrent != false &&
          identical(ref.read(desktopAttachmentActionsProvider), actions);
      if (!current() || choice == null) return;
      if (choice == 'open') {
        await actions.observe('open', () async => widget.onOpen(position));
      } else if (choice == 'copy') {
        final copied = await actions.observe('copy_image', () async {
          final bytes = await widget.readImage!();
          if (!current()) return false;
          return actions.copyImage(bytes, isCurrent: current);
        });
        if (mounted && current() && copied) {
          AppFeedback.success(
            context,
            l10n.copiedToClipboard,
            placement: ToastPlacement.aboveComposer,
          );
        }
      } else {
        saving = true;
        final saved = await actions.observe('save', widget.onSave);
        if (!mounted || !current() || saved == null) return;
        AppFeedback.show(
          context,
          message: l10n.attachmentSavedTo(actions.folderOf(saved)),
          level: FeedbackLevel.success,
          actionLabel: l10n.attachmentShowInFolder,
          onAction: () => unawaited(_showFolder(saved)),
          icon: AppIcons.check,
          placement: ToastPlacement.aboveComposer,
        );
      }
    } catch (error) {
      // observe owns content-free failure diagnostics; this boundary owns UI.
      if (mounted) {
        if (showDownloadLocationError(context, ref, error)) return;
        if (saving && filePreviewSaveOutcomeUnknown(error)) {
          AppFeedback.warning(context, l10n.fileSaveUnconfirmed);
        } else {
          AppFeedback.error(context, l10n.unknownError);
        }
      }
    } finally {
      _menuOpen = false;
    }
  }

  Future<void> _showFolder(String saved) async {
    final actions = ref.read(desktopAttachmentActionsProvider);
    try {
      await actions.observe(
        'show_in_folder',
        () => actions.showInFolder(saved),
      );
    } catch (error) {
      // observe reports the error; the folder handler has no content to log.
      if (mounted) {
        AppFeedback.error(context, AppLocalizations.of(context)!.unknownError);
      }
    }
  }

  PopupMenuItem<String> _item(String value, IconData icon, String label) =>
      PopupMenuItem(
        value: value,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 24),
          child: Row(
            children: [
              Icon(icon),
              const SizedBox(width: AppSpacing.m),
              Flexible(child: Text(label)),
            ],
          ),
        ),
      );

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (!widget.enabled || event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    final menu = event.logicalKey == LogicalKeyboardKey.contextMenu;
    final shiftF10 =
        event.logicalKey == LogicalKeyboardKey.f10 &&
        HardwareKeyboard.instance.isShiftPressed;
    final box = _anchor.currentContext!.findRenderObject()! as RenderBox;
    if (!menu && !shiftF10) {
      if (node.hasPrimaryFocus &&
          (event.logicalKey == LogicalKeyboardKey.enter ||
              event.logicalKey == LogicalKeyboardKey.space)) {
        widget.onOpen(box.localToGlobal(box.size.center(Offset.zero)));
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    unawaited(
      _menu(
        box.localToGlobal(Offset(0, box.size.height + AppSpacing.s)),
        keyboard: true,
      ),
    );
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    if (!PlatformUI.isDesktop) return widget.child;
    return Focus(
      focusNode: _focus,
      skipTraversal: widget.childOwnsFocus,
      canRequestFocus: widget.enabled,
      onFocusChange: (_) => setState(() {}),
      onKeyEvent: _onKey,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onSecondaryTapUp: widget.enabled
            ? (details) => unawaited(_menu(details.globalPosition))
            : null,
        child: Container(
          key: _anchor,
          decoration: BoxDecoration(
            borderRadius: AppRadius.rM,
            boxShadow: _keyboardOrigin && (_focus.hasFocus || _menuOpen)
                ? [
                    BoxShadow(
                      color: context.chroma.accentBorder,
                      spreadRadius: 3,
                    ),
                    BoxShadow(color: context.chroma.canvas, spreadRadius: 1),
                  ]
                : null,
          ),
          child: widget.child,
        ),
      ),
    );
  }
}

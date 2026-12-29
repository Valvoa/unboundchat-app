// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/config/app_icons.dart';
import '../../core/config/motion.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import '../../l10n/app_localizations.dart';

/// A neutral zoomable viewer for one already-decoded image.
///
/// It is deliberately ignorant of where the picture came from: it never reads
/// a file, a vault or a network, so both the ordinary chat and the isolated
/// Hermes surface can push it without either one importing the other.
class FullScreenImageView extends StatefulWidget {
  const FullScreenImageView({
    super.key,
    required this.image,
    required this.onImageError,
    required this.semanticLabel,
    this.onSave,
    this.onShare,
    this.canSave = true,
    this.canShare = true,
  });

  /// The provider the caller already holds; pushing this route decodes no
  /// second copy of the bytes, only a second (larger) bitmap while it is open.
  final ImageProvider<Object> image;

  /// The host reports decode failure without giving this view storage or log dependencies.
  final void Function(Object error, StackTrace? stack) onImageError;
  final String semanticLabel;
  final VoidCallback? onSave;
  final VoidCallback? onShare;

  /// Whether the platform can actually honour the matching callback.
  final bool canSave;
  final bool canShare;

  @override
  State<FullScreenImageView> createState() => _FullScreenImageViewState();

  /// The route the viewer is meant to be pushed with; reduced motion is
  /// instant because the transition carries no meaning of its own.
  static Route<void> route({
    required BuildContext context,
    required ImageProvider<Object> image,
    required void Function(Object error, StackTrace? stack) onImageError,
    required String semanticLabel,
    VoidCallback? onSave,
    VoidCallback? onShare,
    bool canSave = true,
    bool canShare = true,
  }) {
    final duration = AppMotion.accessible(context, AppMotion.standard);
    return PageRouteBuilder<void>(
      transitionDuration: duration,
      reverseTransitionDuration: duration,
      opaque: false,
      barrierColor: Colors.black.withValues(alpha: 0.92),
      pageBuilder: (_, _, _) => FullScreenImageView(
        image: image,
        onImageError: onImageError,
        semanticLabel: semanticLabel,
        onSave: onSave,
        onShare: onShare,
        canSave: canSave,
        canShare: canShare,
      ),
      transitionsBuilder: (_, animation, _, child) => FadeTransition(
        opacity: animation,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.96, end: 1).animate(
            CurvedAnimation(parent: animation, curve: AppMotion.easeOut),
          ),
          child: child,
        ),
      ),
    );
  }
}

class _FullScreenImageViewState extends State<FullScreenImageView>
    with SingleTickerProviderStateMixin {
  final TransformationController _transform = TransformationController();
  late final AnimationController _zoomAnimationController = AnimationController(
    vsync: this,
    duration: AppMotion.med,
  );
  Animation<Matrix4>? _zoomAnimation;
  TapDownDetails? _doubleTapDetails;
  final GlobalKey _imageKey = GlobalKey();

  void _closeIfOutsideImage(TapUpDetails details) {
    final box = _imageKey.currentContext?.findRenderObject();
    if (box is! RenderBox) return;
    final rect = Rect.fromPoints(
      box.localToGlobal(Offset.zero),
      box.localToGlobal(Offset(box.size.width, box.size.height)),
    );
    if (!rect.contains(details.globalPosition)) {
      Navigator.of(context).maybePop();
    }
  }

  void _toggleZoom() {
    final current = _transform.value;
    final zoomed = current.getMaxScaleOnAxis() > 1.01;
    final point = _doubleTapDetails?.localPosition ?? Offset.zero;
    final target = zoomed
        ? Matrix4.identity()
        : (Matrix4.identity()
            ..translateByDouble(point.dx, point.dy, 0, 1)
            ..scaleByDouble(2, 2, 1, 1)
            ..translateByDouble(-point.dx, -point.dy, 0, 1));
    _zoomAnimationController.stop();
    if (AppMotion.reduce(context)) {
      _transform.value = target;
      return;
    }
    _zoomAnimation = Matrix4Tween(begin: current, end: target).animate(
      CurvedAnimation(
        parent: _zoomAnimationController,
        curve: AppMotion.easeOut,
      ),
    );
    _zoomAnimationController
      ..reset()
      ..forward();
  }

  @override
  void initState() {
    super.initState();
    _zoomAnimationController.addListener(() {
      if (_zoomAnimation case final animation?) {
        _transform.value = animation.value;
      }
    });
  }

  @override
  void dispose() {
    _zoomAnimationController.dispose();
    _transform.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final actions = <Widget>[
      if (widget.onSave != null)
        _ViewerAction(
          key: const ValueKey('full-screen-image-save'),
          icon: AppIcons.saveAlt,
          label: l10n.saveToDevice,
          onPressed: widget.canSave ? widget.onSave : null,
        ),
      if (widget.onShare != null)
        _ViewerAction(
          key: const ValueKey('full-screen-image-share'),
          icon: AppIcons.share,
          label: l10n.share,
          onPressed: widget.canShare ? widget.onShare : null,
        ),
    ];
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).maybePop(),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: Colors.transparent,
          body: SafeArea(
            child: Stack(
              children: [
                Positioned.fill(
                  child: GestureDetector(
                    onTapUp: _closeIfOutsideImage,
                    onDoubleTapDown: (details) => _doubleTapDetails = details,
                    onDoubleTap: _toggleZoom,
                    child: Semantics(
                      container: true,
                      explicitChildNodes: true,
                      image: true,
                      label: widget.semanticLabel,
                      child: InteractiveViewer(
                        transformationController: _transform,
                        minScale: 1,
                        maxScale: 4,
                        child: Center(
                          child: Image(
                            key: _imageKey,
                            image: widget.image,
                            fit: BoxFit.contain,
                            errorBuilder: (_, error, stack) {
                              widget.onImageError(error, stack);
                              return Icon(
                                AppIcons.brokenImage,
                                size: 48,
                                color: Colors.white.withValues(alpha: 0.7),
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                PositionedDirectional(
                  top: AppSpacing.s,
                  start: AppSpacing.s,
                  child: _ViewerAction(
                    key: const ValueKey('full-screen-image-close'),
                    icon: AppIcons.close,
                    label: l10n.close,
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                ),
                PositionedDirectional(
                  top: AppSpacing.s,
                  start: 68,
                  end: actions.isEmpty ? AppSpacing.s : 112,
                  child: Padding(
                    padding: const EdgeInsets.only(top: AppSpacing.m),
                    child: ExcludeSemantics(
                      child: Text(
                        widget.semanticLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.supporting.copyWith(
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
                if (actions.isNotEmpty)
                  PositionedDirectional(
                    top: AppSpacing.s,
                    end: AppSpacing.s,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: actions,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// One 44px scrim-backed control; the picture behind it can be any colour.
class _ViewerAction extends StatelessWidget {
  const _ViewerAction({
    super.key,
    required this.icon,
    required this.label,
    this.onPressed,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.xs),
      child: Material(
        color: Colors.black.withValues(alpha: 0.5),
        shape: const CircleBorder(),
        child: IconButton(
          tooltip: label,
          onPressed: onPressed,
          iconSize: 22,
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          icon: Icon(
            icon,
            color: onPressed == null
                ? Colors.white.withValues(alpha: 0.4)
                : Colors.white,
            semanticLabel: label,
          ),
        ),
      ),
    );
  }
}

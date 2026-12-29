// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

/// Named destinations for pixel trails between unrelated screens.
enum PixelFxAnchorId { modelPill, lockLogo, sendWait }

/// Keeps a live global rectangle for a pixel effect destination.
class PixelFxAnchor extends StatefulWidget {
  /// Wraps a destination without changing its layout.
  const PixelFxAnchor({required this.id, required this.child, super.key});

  /// Destination name.
  final PixelFxAnchorId id;

  /// The existing destination widget.
  final Widget child;

  static final Map<PixelFxAnchorId, _PixelFxAnchorState> _mounted = {};

  /// Current global rectangle, if the destination is on screen.
  static Rect? rectOf(PixelFxAnchorId id) => _mounted[id]?._rect;

  @override
  State<PixelFxAnchor> createState() => _PixelFxAnchorState();
}

class _PixelFxAnchorState extends State<PixelFxAnchor> {
  Rect? get _rect {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  @override
  void initState() {
    super.initState();
    PixelFxAnchor._mounted[widget.id] = this;
  }

  @override
  void didUpdateWidget(PixelFxAnchor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.id != widget.id) {
      PixelFxAnchor._mounted.remove(oldWidget.id);
      PixelFxAnchor._mounted[widget.id] = this;
    }
  }

  @override
  void dispose() {
    if (PixelFxAnchor._mounted[widget.id] == this) {
      PixelFxAnchor._mounted.remove(widget.id);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

// SPDX-License-Identifier: MIT
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Reports the floating composer's laid-out size after each changed frame.
class ChatComposerSizeObserver extends SingleChildRenderObjectWidget {
  const ChatComposerSizeObserver({
    super.key,
    required this.onSizeChanged,
    required super.child,
  });

  final ValueChanged<Size> onSizeChanged;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _ComposerSizeObserver(onSizeChanged);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderProxyBox renderObject,
  ) {
    (renderObject as _ComposerSizeObserver).onSizeChanged = onSizeChanged;
  }
}

class _ComposerSizeObserver extends RenderProxyBox {
  _ComposerSizeObserver(this.onSizeChanged);

  ValueChanged<Size> onSizeChanged;
  Size? _reportedSize;
  bool _reportPending = false;

  @override
  void performLayout() {
    super.performLayout();
    if (size == _reportedSize || _reportPending) return;
    _reportPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reportPending = false;
      if (!attached || size == _reportedSize) return;
      _reportedSize = size;
      onSizeChanged(size);
    });
  }
}

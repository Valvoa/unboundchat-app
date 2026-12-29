// SPDX-License-Identifier: MIT
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Measures mounted message parts without requiring globally unique widgets.
///
/// A long positioned-list scroll can mount the same row in two lists. The last
/// attached copy supplies geometry, and detaching either copy preserves the
/// other until its own detach.
class MessageGeometryRegistry {
  final Map<Object, List<RenderBox>> _boxes = {};

  Rect? rectOf(Object? id) {
    final boxes = _boxes[id];
    if (boxes == null) return null;
    for (final box in boxes.reversed) {
      if (box.attached && box.hasSize) {
        return box.localToGlobal(Offset.zero) & box.size;
      }
    }
    return null;
  }

  void _attach(Object id, RenderBox box) {
    (_boxes[id] ??= []).add(box);
  }

  void _detach(Object id, RenderBox box) {
    final boxes = _boxes[id];
    boxes?.remove(box);
    if (boxes?.isEmpty == true) _boxes.remove(id);
  }
}

/// A layout-neutral anchor owned by each mounted copy of a message part.
class MessageGeometry extends SingleChildRenderObjectWidget {
  const MessageGeometry({
    super.key,
    required this.registry,
    required this.id,
    required super.child,
  });

  final MessageGeometryRegistry? registry;
  final Object id;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _MessageGeometryBox(registry, id);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderProxyBox renderObject,
  ) => (renderObject as _MessageGeometryBox).update(registry, id);
}

class _MessageGeometryBox extends RenderProxyBox {
  _MessageGeometryBox(this._registry, this._id);

  MessageGeometryRegistry? _registry;
  Object _id;

  void update(MessageGeometryRegistry? registry, Object id) {
    if (identical(registry, _registry) && id == _id) return;
    if (attached) _registry?._detach(_id, this);
    _registry = registry;
    _id = id;
    if (attached) _registry?._attach(_id, this);
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _registry?._attach(_id, this);
  }

  @override
  void detach() {
    _registry?._detach(_id, this);
    super.detach();
  }
}

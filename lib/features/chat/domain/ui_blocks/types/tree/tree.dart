// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// A source node, addressed by preorder position within this exact block source.
final class UiTreeNode {
  UiTreeNode({
    required this.index,
    required this.depth,
    required this.label,
    this.detail,
    required List<UiTreeNode> children,
  }) : children = List.unmodifiable(children);
  final int index, depth;
  final String label;
  final String? detail;
  final List<UiTreeNode> children;
}

/// A bounded hierarchy with a default expansion depth, independent of local edits.
final class UiTreeBlock extends UiBlock {
  UiTreeBlock({
    required String title,
    required List<UiTreeNode> nodes,
    this.mono = false,
    this.expanded = 2,
  }) : nodes = List.unmodifiable(nodes),
       super(title: title);
  final List<UiTreeNode> nodes;
  final bool mono;
  final int expanded;

  Iterable<UiTreeNode> get allNodes sync* {
    Iterable<UiTreeNode> walk(List<UiTreeNode> nodes) sync* {
      for (final node in nodes) {
        yield node;
        yield* walk(node.children);
      }
    }

    yield* walk(nodes);
  }

  Set<int> get defaultOpen => {
    for (final node in allNodes)
      if (node.children.isNotEmpty && node.depth < expanded) node.index,
  };
}

String _text(Map<String, dynamic> map, String key, int cap) {
  final value = v.text(map, key, truncate: false);
  if (value.isEmpty || value.runes.length > cap) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return value;
}

/// Rejects the whole tree on depth/count overflow, preserving the raw fallback.
UiTreeBlock parseUiTree(Map<String, dynamic> map) {
  final expanded = map.containsKey('expanded')
      ? v.required(map, 'expanded')
      : 2;
  if (expanded is! int) throw UiBlockInvalidReason.wrongType;
  if (expanded < 0 || expanded > 6) throw UiBlockInvalidReason.outOfRange;
  var count = 0;
  List<UiTreeNode> nodes(
    Map<String, dynamic> source,
    String key,
    int depth,
    int min,
  ) {
    final raw = v.objects(source, key, min, 120);
    if (raw.isNotEmpty && depth >= 6) throw UiBlockInvalidReason.tooMany;
    return [
      for (final item in raw)
        (() {
          if (++count > 120) throw UiBlockInvalidReason.tooMany;
          final index = count - 1;
          return UiTreeNode(
            index: index,
            depth: depth,
            label: _text(item, 'label', 120),
            detail: item.containsKey('detail')
                ? _text(item, 'detail', 160)
                : null,
            children: item.containsKey('children')
                ? nodes(item, 'children', depth + 1, 0)
                : const [],
          );
        })(),
    ];
  }

  return UiTreeBlock(
    title: _text(map, 'title', 200),
    mono: v.boolean(map, 'mono'),
    expanded: expanded,
    nodes: nodes(map, 'nodes', 0, 1),
  );
}

List<String> plainUiTree(UiTreeBlock block, UiPlainTextOptions options) => [
  for (final node in block.allNodes)
    '${'  ' * node.depth}${node.label}${node.detail == null ? '' : ' — ${node.detail}'}',
];

/// An absent list uses source defaults; an empty list keeps everything collapsed.
Map<String, dynamic> restoreUiTree(UiTreeBlock block, Map saved) {
  final open = saved['open'];
  if (open is! List) return {};
  final branches = {
    for (final n in block.allNodes)
      if (n.children.isNotEmpty) n.index,
  };
  return {
    'open': open.whereType<int>().where(branches.contains).toSet().toList(),
  };
}

const uiBlockDefinition = UiBlockDefinition<UiTreeBlock>(
  type: 'tree',
  parse: parseUiTree,
  plainText: plainUiTree,
  validateState: restoreUiTree,
);

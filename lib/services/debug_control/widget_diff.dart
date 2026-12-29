// SPDX-License-Identifier: MIT
/// Pure functions for diffing two filtered widget trees produced by
/// [WidgetInspector].
///
/// The diff signature is what makes `steps.jsonl` actionable: instead of
/// trying to render two screenshots side-by-side, the agent can read
/// `treeDiff.appeared` to see which widgets came into existence as a
/// result of a tap, and `treeDiff.disappeared` to see which were torn down.
///
/// Identity is keyed on `key` first, then `semanticLabel`, then a
/// type+text fallback so even unkeyed `Text` widgets contribute to the
/// signal. Nodes without any identifying affordance are ignored — the
/// inspector already drops those before emitting a tree.
class WidgetDiff {
  WidgetDiff._();

  /// Compute appeared/disappeared/textChanged sets between two snapshots.
  ///
  /// Both [pre] and [post] are the `tree` arrays returned by
  /// `WidgetInspector.snapshot`. Returns a JSON-serializable map suitable
  /// for embedding in a `steps.jsonl` entry.
  static Map<String, dynamic> compute(
    List<Map<String, dynamic>> pre,
    List<Map<String, dynamic>> post,
  ) {
    final preMap = _index(pre);
    final postMap = _index(post);

    final appeared = <String>[];
    final disappeared = <String>[];
    final textChanged = <Map<String, String>>[];

    for (final id in postMap.keys) {
      if (!preMap.containsKey(id)) {
        appeared.add(id);
      } else {
        final preText = (preMap[id]?['text'] ?? '') as String;
        final postText = (postMap[id]?['text'] ?? '') as String;
        if (preText != postText) {
          textChanged.add({'id': id, 'from': preText, 'to': postText});
        }
      }
    }
    for (final id in preMap.keys) {
      if (!postMap.containsKey(id)) {
        disappeared.add(id);
      }
    }

    appeared.sort();
    disappeared.sort();
    textChanged.sort((a, b) => a['id']!.compareTo(b['id']!));

    return {
      'appeared': appeared,
      'disappeared': disappeared,
      'textChanged': textChanged,
    };
  }

  /// Build a map from synthetic identity to the entry, skipping nodes that
  /// would collide. We prefer the most specific available identifier so
  /// the diff stays stable even when the visible-text content of a Text
  /// widget changes (the synthetic id remains the same; the text-changed
  /// signal fires).
  static Map<String, Map<String, dynamic>> _index(
    List<Map<String, dynamic>> tree,
  ) {
    final out = <String, Map<String, dynamic>>{};
    for (final node in tree) {
      // Skip the truncation marker emitted by the inspector when the tree
      // hits its byte cap.
      if (node['truncated'] == true) continue;
      final id = _identityFor(node);
      if (id == null) continue;
      // First wins. Subsequent collisions on the same identity (rare —
      // typically only when two separate widgets share a non-unique
      // ValueKey) are dropped from the diff so we don't double-count.
      out.putIfAbsent(id, () => node);
    }
    return out;
  }

  static String? _identityFor(Map<String, dynamic> node) {
    final key = node['key'] as String?;
    if (key != null && key.isNotEmpty) return 'key:$key';
    final label = node['semanticLabel'] as String?;
    if (label != null && label.isNotEmpty) {
      // Add type to disambiguate identical labels on different widgets
      // (e.g. two "Send" buttons in a tab bar layout).
      return 'sem:${node['type']}:$label';
    }
    final text = node['text'] as String?;
    if (text != null && text.isNotEmpty) {
      return 'text:${node['type']}:$text';
    }
    return null;
  }
}

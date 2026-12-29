import 'dart:async';

import '../../../features/agent/domain/agent_browser_snapshot.dart';

/// This callback must bound each call and retain its exact transport owner.
/// It must throw on timeout, and must never execute in a page's main world.
typedef BrowserCdpTransport =
    Future<Object?> Function(String method, Map<String, Object?> arguments);

/// Optional browser facts. Missing features always preserve the JS reader.
class BrowserCdpObservationResult {
  const BrowserCdpObservationResult({
    required this.doc,
    required this.status,
    required this.facts,
    required this.features,
    required this.limited,
  });

  final String doc;
  final String status;
  final Map<String, Map<String, Object?>> facts;
  final Map<String, String> features;
  final bool limited;
}

/// Bounded CDP probes over already observed backend-node identities.
///
/// The caller owns the transport, current-document fence and secret redactor.
/// Native text is batched through the private sanitizeObservationText helper
/// before any labels leave this reader; the transport never learns field values.
/// These hints never mint refs, approve actions or change a JS hit-test result.
/// Reading ideas adapted from browser-use (MIT, Copyright (c) 2024 Gregor Zunic).
/// See assets/agent_skills/NOTICE.md for the full notice and pinned source.
class BrowserCdpObservations {
  const BrowserCdpObservations({
    required this.transport,
    required this.isCurrent,
    required this.sanitizeObservationText,
  });

  final BrowserCdpTransport transport;
  final bool Function() isCurrent;

  /// Batches labels through the owning private page reader. Never fetch values.
  /// The callback bounds each call and retains the exact document owner.
  final Future<List<String>> Function(List<String>) sanitizeObservationText;

  /// Resolves a small sample through the page's private ref owner.
  Future<BrowserCdpObservationResult> readPage({
    required BrowserAxSnapshot snapshot,
    required Future<int?> Function(String ref) resolveBackendNode,
    bool scanListeners = false,
  }) async {
    if (snapshot.isContinuation || snapshot.scanChunk) {
      return BrowserCdpObservationResult(
        doc: snapshot.doc,
        status: 'partial',
        facts: const {},
        features: const {},
        limited: true,
      );
    }
    final refs = <int, String>{};
    final clock = Stopwatch()..start();
    if (!snapshot.isContinuation && !snapshot.scanChunk) {
      for (final node
          in snapshot.nodes.where((node) => node.sensitive == null).take(32)) {
        if (!isCurrent() || clock.elapsedMilliseconds >= 5000) break;
        final id = await resolveBackendNode(node.ref);
        if (id != null && id > 0) refs[id] = node.ref;
      }
    }
    return read(doc: snapshot.doc, refs: refs, scanListeners: scanListeners);
  }

  Future<BrowserCdpObservationResult> read({
    required String doc,
    required Map<int, String> refs,
    Set<String> sensitiveRefs = const {},
    bool scanListeners = false,
  }) async {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(doc) ||
        refs.keys.any((id) => id <= 0) ||
        refs.values.any((ref) => !isBrowserOpaqueRef(ref))) {
      throw const FormatException('Invalid CDP observation owner');
    }
    final identities = Map<int, String>.fromEntries(refs.entries.take(3000));
    final facts = <String, Map<String, Object?>>{};
    final features = <String, String>{};
    var limited = refs.length > identities.length;
    var calls = 0;
    final budget = Stopwatch()..start();
    String clean(Object? value) {
      final text = value?.toString() ?? '';
      return text.substring(0, text.length.clamp(0, 2048));
    }

    Map<String, Object?>? fact(Object? id) {
      final ref = identities[id];
      if (ref == null || sensitiveRefs.contains(ref)) return null;
      return facts.putIfAbsent(ref, () => <String, Object?>{});
    }

    Future<Map?> request(
      String feature,
      String method,
      Map<String, Object?> args,
    ) async {
      if (budget.elapsedMilliseconds >= 5000) {
        features[feature] = 'timedOut';
        limited = true;
        return null;
      }
      if (!isCurrent() || ++calls > 136) {
        features[feature] = 'unavailable';
        limited = true;
        return null;
      }
      try {
        final raw = await transport(method, args);
        if (!isCurrent()) return null;
        if (raw is! Map) {
          features[feature] = 'unsupported';
          return null;
        }
        features[feature] = 'available';
        return raw;
        // log-hygiene: ignore The returned feature status visibly reports the optional CDP probe's outcome.
      } on Object catch (error) {
        features[feature] =
            error is BrowserCdpObservationTimeout || error is TimeoutException
            ? 'timedOut'
            : 'unsupported';
        return null;
      }
    }

    final ax = await request('ax', 'Accessibility.getFullAXTree', {});
    final axNodes = ax?['nodes'];
    if (axNodes is List) {
      limited |= axNodes.length > 3000;
      for (final raw in axNodes.take(3000)) {
        if (raw is! Map || raw['ignored'] == true) continue;
        final target = fact(raw['backendDOMNodeId']);
        if (target == null) continue;
        for (final key in ['role', 'name', 'description']) {
          final value = raw[key];
          if (value is Map && value['value'] is String) {
            target[key] = clean(value['value']);
          }
        }
        final properties = raw['properties'];
        if (properties is! List) continue;
        for (final property in properties.take(30)) {
          if (property is! Map) continue;
          final name = property['name'];
          if (![
            'checked',
            'selected',
            'expanded',
            'pressed',
            'disabled',
            'required',
            'readonly',
            'invalid',
            'focusable',
            'editable',
            'settable',
            'keyshortcuts',
          ].contains(name)) {
            continue;
          }
          final value = property['value'];
          if (value is! Map) continue;
          target[name as String] = value['value'] is bool
              ? value['value']
              : clean(value['value']);
        }
      }
    }
    final paint = await request('paint', 'DOMSnapshot.captureSnapshot', {
      'computedStyles': <String>[],
      'includePaintOrder': true,
      'includeDOMRects': true,
    });
    final documents = paint?['documents'];
    if (documents is List) {
      limited |= documents.length > 20;
      final frameOwners = <int, String>{};
      for (final document in documents.take(20)) {
        if (document is! Map || document['nodes'] is! Map) continue;
        final nodes = document['nodes'] as Map;
        final ids = nodes['backendNodeId'],
            children = nodes['contentDocumentIndex'];
        if (ids is! List || children is! Map) continue;
        final indexes = children['index'], values = children['value'];
        if (indexes is! List || values is! List) continue;
        for (
          var i = 0;
          i < indexes.length && i < values.length && i < 3000;
          i++
        ) {
          final index = indexes[i], child = values[i];
          if (index is! int ||
              index < 0 ||
              index >= ids.length ||
              child is! int ||
              child < 0 ||
              child >= 20) {
            continue;
          }
          final ref = identities[ids[index]];
          if (ref != null && !sensitiveRefs.contains(ref)) {
            frameOwners[child] = ref;
          }
        }
      }
      for (
        var documentIndex = 0;
        documentIndex < documents.length && documentIndex < 20;
        documentIndex++
      ) {
        final document = documents[documentIndex];
        if (document is! Map) continue;
        final nodes = document['nodes'], layout = document['layout'];
        if (nodes is! Map || layout is! Map) continue;
        final ids = nodes['backendNodeId'], indexes = layout['nodeIndex'];
        if (ids is! List || indexes is! List) continue;
        limited |= indexes.length > 3000;
        for (var i = 0; i < indexes.length && i < 3000; i++) {
          final index = indexes[i];
          if (index is! int || index < 0 || index >= ids.length) continue;
          final target = fact(ids[index]);
          if (target == null) continue;
          // Bounds are document coordinates; retain safe frame/scroll context
          // so the transport can compose geometry without exposing CDP ids.
          final owner = frameOwners[documentIndex];
          if (owner != null) target['frameOwnerRef'] = owner;
          final scrollX = document['scrollOffsetX'],
              scrollY = document['scrollOffsetY'];
          if (scrollX is num &&
              scrollY is num &&
              scrollX.isFinite &&
              scrollY.isFinite &&
              scrollX.abs() <= 10000000 &&
              scrollY.abs() <= 10000000) {
            target['documentScroll'] = {'x': scrollX, 'y': scrollY};
          }
          final bounds = layout['bounds'], orders = layout['paintOrders'];
          if (bounds is List && i < bounds.length) {
            final box = bounds[i];
            if (box is List &&
                box.length == 4 &&
                box.every(
                  (n) => n is num && n.isFinite && n.abs() <= 10000000,
                )) {
              target['bounds'] = List<num>.from(box);
            }
          }
          if (orders is List && i < orders.length && orders[i] is int) {
            target['paintOrder'] = orders[i];
          }
        }
      }
    }
    // Bound the CDP response itself, not just our walk of a full document.
    for (final entry in identities.entries.take(32)) {
      if (!isCurrent() || sensitiveRefs.contains(entry.value)) continue;
      final described = await request('closedShadow', 'DOM.describeNode', {
        'backendNodeId': entry.key,
        'depth': 1,
        'pierce': true,
      });
      final node = described?['node'];
      if (node is! Map) continue;
      final shadows = node['shadowRoots'];
      if (shadows is List &&
          shadows
              .take(20)
              .any(
                (root) => root is Map && root['shadowRootType'] == 'closed',
              )) {
        fact(entry.key)?['closedShadow'] = true;
      }
    }
    limited |= identities.length > 32;
    // A small listener sample is useful; resolving every page node stalls CDP.
    // DOMDebugger inspects native nodes without evaluating page code.
    if (scanListeners) {
      for (final entry in identities.entries.take(32)) {
        if (!isCurrent() || sensitiveRefs.contains(entry.value)) continue;
        final resolved = await request('listeners', 'DOM.resolveNode', {
          'backendNodeId': entry.key,
          'objectGroup': 'unbound_observations_$doc',
        });
        final object = resolved?['object'];
        if (object is! Map || object['objectId'] is! String) continue;
        final id = object['objectId'] as String;
        try {
          final listeners = await request(
            'listeners',
            'DOMDebugger.getEventListeners',
            {'objectId': id, 'depth': 1, 'pierce': false},
          );
          final items = listeners?['listeners'];
          if (items is List) {
            fact(entry.key)?['clickListener'] = items
                .take(100)
                .any(
                  (item) =>
                      item is Map &&
                      [
                        'click',
                        'mousedown',
                        'mouseup',
                        'pointerdown',
                        'pointerup',
                      ].contains(item['type']),
                );
          }
        } finally {
          await request('listenerCleanup', 'Runtime.releaseObject', {
            'objectId': id,
          });
        }
      }
      limited |= identities.length > 32;
    } else {
      features['listeners'] = 'unavailable';
    }
    final labels = <String>[];
    final slots = <(Map<String, Object?>, String)>[];
    for (final target in facts.values) {
      for (final key in target.keys.toList()) {
        final value = target[key];
        if (value is! String) continue;
        target.remove(key);
        if (labels.length >= 3000) {
          limited = true;
          continue;
        }
        labels.add(value);
        slots.add((target, key));
      }
    }
    try {
      for (var start = 0; start < labels.length; start += 64) {
        if (!isCurrent()) break;
        if (budget.elapsedMilliseconds >= 5000) {
          throw const BrowserCdpObservationTimeout();
        }
        final batch = labels.sublist(
          start,
          (start + 64).clamp(0, labels.length),
        );
        final sanitized = await sanitizeObservationText(batch);
        if (!isCurrent()) break;
        if (sanitized.length != batch.length ||
            sanitized.any((text) => text.length > 200)) {
          throw const FormatException('Invalid sanitized browser labels');
        }
        for (var i = 0; i < sanitized.length; i++) {
          final (target, key) = slots[start + i];
          target[key] = sanitized[i];
        }
      }
      features['sanitizer'] = 'available';
      // log-hygiene: ignore The returned sanitizer feature status reports the refused labels.
    } on Object catch (error) {
      for (final (target, key) in slots) {
        target.remove(key);
      }
      limited = true;
      features['sanitizer'] =
          error is BrowserCdpObservationTimeout || error is TimeoutException
          ? 'timedOut'
          : 'unsupported';
    }
    return BrowserCdpObservationResult(
      doc: doc,
      status: isCurrent() ? 'ok' : 'stale',
      facts: isCurrent() ? facts : const {},
      features: features,
      limited: limited,
    );
  }
}

/// A bounded transport can use this safe timeout marker without page details.
class BrowserCdpObservationTimeout implements Exception {
  const BrowserCdpObservationTimeout();
}

// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'agent_browser_session.dart';

final _browserOpaqueRefPattern = RegExp(
  r'^(?:f[1-9][0-9]*)?e[1-9][0-9]*(?:_[A-Za-z0-9_-]{22})?$',
);

/// Validates bounded opaque page/frame refs without parsing numeric identity.
bool isBrowserOpaqueRef(String ref) =>
    ref.length <= 120 && _browserOpaqueRefPattern.hasMatch(ref);

typedef BrowserFieldClassifier =
    BrowserFormFieldSensitivity Function({
      String? inputType,
      String? name,
      String? autocomplete,
      String? label,
    });

/// Parsed, bounded observations from the untrusted page agent.
class BrowserAxSnapshot {
  const BrowserAxSnapshot({
    required this.sessionId,
    required this.doc,
    required this.rev,
    required this.url,
    required this.title,
    required this.viewport,
    required this.nodes,
    required this.frames,
    required this.scrollRoots,
    required this.text,
    required this.truncated,
    required this.offset,
    this.nextOffset,
    this.delta,
    this.pageChanged = false,
    this.scanLimited = false,
    this.scanExhausted = false,
    this.contentSignal,
    this.continuation,
    this.isContinuation = false,
    this.scanChunk = false,
    this.sourceSnapshotRev,
  });

  factory BrowserAxSnapshot.parse(
    Object? payload, {
    required String sessionId,
    BrowserFieldClassifier? classifyField,
  }) {
    final map = _object(payload);
    final doc = _string(map, 'doc', 64);
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(doc)) {
      throw const FormatException('Invalid browser document id');
    }
    final rev = _integer(map, 'rev', 1, 1 << 31);
    final url = Uri.tryParse(_string(map, 'url', 2048));
    if (url == null || !['http', 'https'].contains(url.scheme)) {
      throw const FormatException('Invalid browser URL');
    }
    final rawNodes = _list(map, 'nodes', 3000)
        .map((raw) {
          final node = _object(raw);
          final inferred = classifyField?.call(
            inputType: node['inputType'] is String
                ? node['inputType'] as String
                : null,
            name: node['fieldName'] is String
                ? node['fieldName'] as String
                : null,
            autocomplete: node['autocomplete'] is String
                ? node['autocomplete'] as String
                : null,
            label: node['name'] is String ? node['name'] as String : null,
          );
          final inferredKind = switch (inferred) {
            BrowserFormFieldSensitivity.credential => 'credential',
            BrowserFormFieldSensitivity.payment => 'payment',
            BrowserFormFieldSensitivity.oneTimeCode => 'otp',
            BrowserFormFieldSensitivity.governmentId => 'government_id',
            BrowserFormFieldSensitivity.personal => 'personal',
            _ => null,
          };
          return <String, dynamic>{
            ...node,
            if (node['sensitive'] == null && inferredKind != null)
              'sensitive': inferredKind,
          };
        })
        .toList(growable: false);
    final rawFrames = _list(map, 'frames', 200);
    final rawRoots = _list(map, 'scrollRoots', 200);
    final secrets = <String>[];
    var safeText = _string(map, 'text', 50000);
    var safeTitle = _string(map, 'title', 300);
    for (final rawNode in rawNodes) {
      if (rawNode['sensitive'] == null) continue;
      final value = rawNode['value'];
      if (value is String && value.isNotEmpty && value != '<redacted>') {
        secrets.add(value);
        safeText = safeText.replaceAll(value, '<redacted>');
        safeTitle = safeTitle.replaceAll(value, '<redacted>');
      }
    }
    return BrowserAxSnapshot(
      sessionId: sessionId,
      doc: doc,
      rev: rev,
      url: url,
      title: safeTitle,
      viewport: BrowserAxViewport.parse(map['viewport']),
      nodes: rawNodes
          .map((node) => BrowserAxNode.parse(_redactNodeStrings(node, secrets)))
          .toList(growable: false),
      frames: rawFrames.map(BrowserAxFrame.parse).toList(growable: false),
      scrollRoots: rawRoots
          .map((item) {
            if (item is! String ||
                item.length > 120 ||
                !isBrowserOpaqueRef(item)) {
              throw const FormatException('Invalid scroll root');
            }
            return item;
          })
          .toList(growable: false),
      text: safeText,
      truncated: _boolean(map, 'truncated'),
      offset: _integer(map, 'offset', 0, 3000),
      nextOffset: map['nextOffset'] == null
          ? null
          : _integer(map, 'nextOffset', 0, 3000),
      isContinuation: map['isContinuation'] == true,
      scanChunk: map['scanChunk'] == true,
      sourceSnapshotRev: map['sourceSnapshotRev'] == null
          ? null
          : _integer(map, 'sourceSnapshotRev', 1, rev),
      pageChanged: map['pageChanged'] == true,
      scanLimited: map['scanLimited'] == true,
      scanExhausted: map['scanExhausted'] == true,
      contentSignal: _optionalString(map, 'contentSignal', 64),
      continuation: map['continuation'] == null
          ? null
          : BrowserAxContinuation.parse(map['continuation'], doc: doc),
      delta: map['delta'] == null
          ? null
          : BrowserAxDelta.parse(_redactDelta(map['delta'], secrets)),
    );
  }

  final String sessionId;
  final String doc;
  final int rev;
  final Uri url;
  final String title;
  final BrowserAxViewport viewport;
  final List<BrowserAxNode> nodes;
  final List<BrowserAxFrame> frames;
  final List<String> scrollRoots;
  final String text;
  final bool truncated;
  final int offset;
  final int? nextOffset;
  final BrowserAxDelta? delta;
  final bool pageChanged;
  final bool scanLimited;
  final bool scanExhausted;
  final String? contentSignal;
  final BrowserAxContinuation? continuation;

  /// A cached text chunk adds lines without a new node/frame observation.
  final bool isContinuation;

  /// A resumed walk contains only part of the current document.
  final bool scanChunk;

  /// The revision that supplied the nodes for this text chunk.
  final int? sourceSnapshotRev;

  Map<String, Object?> toToolJson() => {
    'session_id': sessionId,
    'doc': doc,
    'rev': rev,
    'url': _publicUrl(url),
    'title': title,
    'viewport': viewport.toJson(),
    'text': text,
    'is_continuation': isContinuation,
    'scan_chunk': scanChunk,
    if (sourceSnapshotRev != null) 'source_snapshot_rev': sourceSnapshotRev,
    // An absent count means no new observation; zero means an observed empty
    // page. Consumers must retain prior node facts for cached text chunks.
    if (!isContinuation) ...{
      'node_count': nodes.length,
      'frame_count': frames.length,
      'scroll_roots': scrollRoots,
    },
    'page_changed': pageChanged,
    'scan_limited': scanLimited,
    'scan_exhausted': scanExhausted,
    if (contentSignal != null) 'content_signal': contentSignal,
    if (continuation != null) 'continuation': continuation!.toJson(),
    'truncated': truncated,
    'offset': offset,
    if (nextOffset != null) 'next_offset': nextOffset,
    if (delta != null) 'delta': delta!.toJson(),
  };
}

Map<String, dynamic> _redactNodeStrings(
  Map<String, dynamic> node,
  List<String> secrets,
) => {
  for (final entry in node.entries)
    entry.key:
        entry.value is String &&
            !['ref', 'parent', 'coveredBy'].contains(entry.key)
        ? secrets.fold<String>(
            entry.value as String,
            (text, secret) => text.replaceAll(secret, '<redacted>'),
          )
        : entry.value,
};

Map<String, dynamic> _redactDelta(Object? value, List<String> secrets) {
  final map = _object(value);
  return {
    ...map,
    for (final key in ['added', 'updated'])
      key: _list(
        map,
        key,
        30,
      ).map((node) => _redactNodeStrings(_object(node), secrets)).toList(),
  };
}

class BrowserAxViewport {
  const BrowserAxViewport({
    required this.width,
    required this.height,
    required this.dpr,
    required this.scrollX,
    required this.scrollY,
    required this.scrollHeight,
  });

  factory BrowserAxViewport.parse(Object? value) {
    final map = _object(value);
    return BrowserAxViewport(
      width: _number(map, 'w', 0, 10000),
      height: _number(map, 'h', 0, 10000),
      dpr: _number(map, 'dpr', 0.1, 20),
      scrollX: _number(map, 'scrollX', -10000000, 10000000),
      scrollY: _number(map, 'scrollY', -10000000, 10000000),
      scrollHeight: _number(
        map,
        'scrollHeight',
        0,
        double.maxFinite,
      ).clamp(0, 10000000).toDouble(),
    );
  }

  final double width;
  final double height;
  final double dpr;
  final double scrollX;
  final double scrollY;
  final double scrollHeight;

  Map<String, Object?> toJson() => {
    'w': width,
    'h': height,
    'dpr': dpr,
    'scrollX': scrollX,
    'scrollY': scrollY,
    'scrollHeight': scrollHeight,
  };
}

class BrowserAxNode {
  const BrowserAxNode({
    required this.ref,
    required this.role,
    required this.name,
    required this.depth,
    required this.view,
    this.parent,
    this.hit,
    this.coveredBy,
    this.hint,
    this.value,
    this.sensitive,
    this.actionable = false,
    this.disabled = false,
    this.level,
    this.checked,
    this.states = const {},
    this.scroll,
    this.newState = false,
    this.textClipped = false,
  });

  factory BrowserAxNode.parse(Object? value) {
    final map = _object(value);
    final ref = _string(map, 'ref', 120);
    if (!isBrowserOpaqueRef(ref)) {
      throw const FormatException('Invalid browser ref');
    }
    final view = _string(map, 'view', 20);
    if (!['visible', 'offscreen', 'hidden'].contains(view)) {
      throw const FormatException('Invalid browser view');
    }
    final sensitive = _optionalString(map, 'sensitive', 30);
    if (sensitive != null &&
        ![
          'credential',
          'payment',
          'otp',
          'government_id',
          'personal',
        ].contains(sensitive)) {
      throw const FormatException('Invalid browser sensitivity');
    }
    return BrowserAxNode(
      ref: ref,
      role: _string(map, 'role', 40),
      name: _string(map, 'name', 200),
      depth: _integer(map, 'depth', 0, 100),
      view: view,
      parent: _optionalString(map, 'parent', 120),
      hit: _optionalString(map, 'hit', 20),
      coveredBy: _optionalString(map, 'coveredBy', 120),
      hint: _optionalString(map, 'hint', 200),
      value: sensitive == null
          ? _optionalString(map, 'value', 300)
          : map.containsKey('value')
          ? '<redacted>'
          : null,
      sensitive: sensitive,
      actionable: map['actionable'] == true,
      disabled: map['disabled'] == true,
      level: map['level'] is int ? _integer(map, 'level', 1, 6) : null,
      checked: map['checked'] is bool ? map['checked'] as bool : null,
      states: _nodeStates(map),
      scroll: map['scroll'] == null
          ? null
          : BrowserAxScroll.parse(map['scroll']),
      newState: map['newState'] == true,
      textClipped: map['textClipped'] == true,
    );
  }

  final String ref;
  final String role;
  final String name;
  final int depth;
  final String view;
  final String? parent;
  final String? hit;
  final String? coveredBy;
  final String? hint;
  final String? value;
  final String? sensitive;
  final bool actionable;
  final bool disabled;
  final int? level;
  final bool? checked;
  final Map<String, Object?> states;
  final BrowserAxScroll? scroll;
  final bool newState;
  final bool textClipped;
}

/// Read tokens carry the document and scope; they grant no action authority.
class BrowserAxContinuation {
  const BrowserAxContinuation({
    required this.doc,
    required this.rev,
    required this.scope,
    this.offset,
  });

  factory BrowserAxContinuation.parse(Object? value, {required String doc}) {
    final map = _object(value);
    if (_string(map, 'doc', 64) != doc) {
      throw const FormatException('Invalid continuation document');
    }
    return BrowserAxContinuation(
      doc: doc,
      rev: _integer(map, 'rev', 1, 1 << 31),
      scope: _string(map, 'scope', 200),
      offset: map['offset'] == null ? null : _integer(map, 'offset', 0, 3000),
    );
  }

  final String doc;
  final int rev;
  final String scope;
  final int? offset;

  Map<String, Object?> toJson() => {
    'doc': doc,
    'rev': rev,
    'scope': scope,
    'offset': offset,
  };
}

/// A retained scroll target can expose either axis without claiming a click.
class BrowserAxScroll {
  const BrowserAxScroll({this.x, this.y});

  factory BrowserAxScroll.parse(Object? value) {
    final map = _object(value);
    if (map['x'] == null && map['y'] == null) {
      throw const FormatException('Invalid scroll axes');
    }
    return BrowserAxScroll(
      x: map['x'] == null ? null : BrowserAxScrollAxis.parse(map['x']),
      y: map['y'] == null ? null : BrowserAxScrollAxis.parse(map['y']),
    );
  }

  final BrowserAxScrollAxis? x;
  final BrowserAxScrollAxis? y;

  Map<String, Object?> toJson() => {'x': x?.toJson(), 'y': y?.toJson()};
}

/// Scroll positions and ends are bounded page facts, never readiness proof.
class BrowserAxScrollAxis {
  const BrowserAxScrollAxis({
    required this.position,
    required this.max,
    required this.atStart,
    required this.atEnd,
  });

  factory BrowserAxScrollAxis.parse(Object? value) {
    final map = _object(value);
    final rawMax = _number(map, 'max', 0, double.maxFinite);
    final max = rawMax.clamp(0, 10000000).toDouble();
    return BrowserAxScrollAxis(
      position: _number(
        map,
        'position',
        0,
        double.maxFinite,
      ).clamp(0, max).toDouble(),
      max: max,
      atStart: _boolean(map, 'atStart'),
      atEnd: _boolean(map, 'atEnd'),
    );
  }

  final double position;
  final double max;
  final bool atStart;
  final bool atEnd;

  Map<String, Object?> toJson() => {
    'position': position,
    'max': max,
    'atStart': atStart,
    'atEnd': atEnd,
  };
}

Map<String, Object?> _nodeStates(Map<String, dynamic> map) => {
  for (final key in ['selected', 'expanded', 'required', 'readOnly'])
    if (map.containsKey(key)) key: _boolean(map, key),
  for (final key in [
    'checkedState',
    'pressed',
    'invalid',
    'description',
    'format',
    'min',
    'max',
    'step',
    'valuenow',
    'valuetext',
    'current',
    'validationMessage',
    'pagination',
  ])
    if (map.containsKey(key)) key: _string(map, key, 200),
};

class BrowserAxFrame {
  const BrowserAxFrame({
    required this.ref,
    required this.origin,
    required this.opaque,
  });

  factory BrowserAxFrame.parse(Object? value) {
    final map = _object(value);
    return BrowserAxFrame(
      ref: _string(map, 'ref', 120),
      origin: _string(map, 'origin', 2048),
      opaque: _boolean(map, 'opaque'),
    );
  }

  final String ref;
  final String origin;
  final bool opaque;
}

class BrowserAxDelta {
  const BrowserAxDelta({
    required this.baseRev,
    required this.added,
    required this.updated,
    required this.removed,
  });

  factory BrowserAxDelta.parse(Object? value) {
    final map = _object(value);
    return BrowserAxDelta(
      baseRev: _integer(map, 'baseRev', 1, 1 << 31),
      added: _list(map, 'added', 30).map(BrowserAxNode.parse).toList(),
      updated: _list(map, 'updated', 30).map(BrowserAxNode.parse).toList(),
      removed: _list(map, 'removed', 30).map((item) {
        if (item is! String || item.length > 120) {
          throw const FormatException('Invalid removed ref');
        }
        return item;
      }).toList(),
    );
  }

  final int baseRev;
  final List<BrowserAxNode> added;
  final List<BrowserAxNode> updated;
  final List<String> removed;

  Map<String, Object?> toJson() => {
    'base_rev': baseRev,
    'added': added.map((node) => node.ref).toList(),
    'updated': updated.map((node) => node.ref).toList(),
    'removed': removed,
  };
}

enum BrowserActionCode {
  ok('OK'),
  staleRef('STALE_REF'),
  notVisible('NOT_VISIBLE'),
  covered('COVERED'),
  disabled('DISABLED'),
  frameUnavailable('FRAME_UNAVAILABLE'),
  needsNative('NEEDS_NATIVE'),
  needsUser('NEEDS_USER'),
  timeout('TIMEOUT'),
  invalid('INVALID');

  const BrowserActionCode(this.wireName);
  final String wireName;
}

class BrowserActionRequest {
  const BrowserActionRequest({
    required this.doc,
    this.ref,
    required this.action,
    this.expectRole,
    this.expectName,
    this.text,
    this.key,
    this.values,
    this.checked,
    this.direction,
    this.scrollMode,
    this.scrollText,
    this.amount,
    this.submit = false,
    this.clear = false,
    this.approvedSubmit,
  });

  final String doc;
  final String? ref;
  final String action;
  final String? expectRole;
  final String? expectName;
  final String? text;
  final String? key;
  final List<String>? values;
  final bool? checked;
  final String? direction;
  final String? scrollMode;
  final String? scrollText;
  final int? amount;
  final bool submit;
  final bool clear;
  final Map<String, String>? approvedSubmit;

  BrowserActionRequest withApproval(Map<String, String> approval) =>
      BrowserActionRequest(
        doc: doc,
        ref: ref,
        action: action,
        expectRole: expectRole,
        expectName: expectName,
        text: text,
        key: key,
        values: values,
        checked: checked,
        direction: direction,
        scrollMode: scrollMode,
        scrollText: scrollText,
        amount: amount,
        submit: submit,
        clear: clear,
        approvedSubmit: approval,
      );

  Map<String, Object?> toJson() => {
    'doc': doc,
    if (ref != null) 'ref': ref,
    'action': action,
    if (expectRole != null || expectName != null)
      'expect': {
        if (expectRole != null) 'role': expectRole,
        if (expectName != null) 'name': expectName,
      },
    if (text != null) 'text': text,
    if (key != null) 'key': key,
    if (values != null) 'values': values,
    if (checked != null) 'checked': checked,
    if (direction != null) 'direction': direction,
    if (scrollMode != null) 'mode': scrollMode,
    if (scrollText != null) 'text': scrollText,
    if (amount != null) 'amount': amount,
    if (submit) 'submit': true,
    if (clear) 'clear': true,
    'approvedSubmit': ?approvedSubmit,
  };
}

class BrowserActionOutcome {
  const BrowserActionOutcome({
    required this.code,
    required this.beforeRev,
    required this.afterRev,
    required this.url,
    required this.navigated,
    required this.changedRefs,
    this.detail,
    this.input,
    this.movement,
  });

  factory BrowserActionOutcome.parse(Object? value) {
    final map = _object(value);
    final codeName = _string(map, 'code', 30);
    final codes = BrowserActionCode.values.where(
      (code) => code.wireName == codeName,
    );
    if (codes.isEmpty) {
      throw const FormatException('Invalid browser action code');
    }
    final url = Uri.tryParse(_string(map, 'url', 2048));
    if (url == null) throw const FormatException('Invalid browser action URL');
    return BrowserActionOutcome(
      code: codes.first,
      beforeRev: _integer(map, 'beforeRev', 0, 1 << 31),
      afterRev: _integer(map, 'afterRev', 0, 1 << 31),
      url: url,
      navigated: _boolean(map, 'navigated'),
      changedRefs: _list(map, 'changedRefs', 100)
          .map(
            (item) => item is String && item.length <= 120
                ? item
                : throw const FormatException('Invalid changed ref'),
          )
          .toList(),
      input: ['js', 'native'].contains(map['input'])
          ? map['input'] as String
          : null,
      movement: map['movement'] is Map
          ? {
              'moved': _boolean(_object(map['movement']), 'moved'),
              'position': (map['movement'] as Map)['position'] == null
                  ? null
                  : BrowserAxScroll.parse(
                      (map['movement'] as Map)['position'],
                    ).toJson(),
            }
          : null,
      detail: map['detail'] == null
          ? null
          : cleanBrowserActionDetail(map['detail']),
    );
  }

  final BrowserActionCode code;
  final int beforeRev;
  final int afterRev;
  final Uri url;
  final bool navigated;
  final List<String> changedRefs;
  final Object? detail;
  final String? input;
  final Map<String, Object?>? movement;

  bool get ok => code == BrowserActionCode.ok;

  Map<String, Object?> toToolJson() => {
    'ok': ok,
    if (input != null) 'input': input,
    if (movement != null) 'movement': movement,
    'code': code.wireName,
    'before_rev': beforeRev,
    'after_rev': afterRev,
    'url': _publicUrl(url),
    'navigated': navigated,
    'changed_refs': changedRefs,
    if (detail != null) 'detail': detail,
  };
}

class BrowserEffectClassification {
  const BrowserEffectClassification({
    required this.effect,
    required this.risk,
    required this.method,
    required this.host,
    required this.name,
    required this.fields,
    required this.actionUrl,
    required this.enctype,
    required this.payloadFields,
  });

  factory BrowserEffectClassification.parse(Object? value) {
    final map = _object(value);
    final effect = _string(map, 'effect', 20);
    final risk = _string(map, 'risk', 20);
    if (![
          'navigate',
          'toggle',
          'input',
          'transmit',
          'unknown',
        ].contains(effect) ||
        !['none', 'high', 'payment'].contains(risk)) {
      throw const FormatException('Invalid browser effect');
    }
    return BrowserEffectClassification(
      effect: effect,
      risk: risk,
      method: _string(map, 'method', 12),
      host: _string(map, 'action_url_host', 255),
      name: _string(map, 'name', 200),
      actionUrl: _string(map, 'action_url', 2048),
      enctype: _string(map, 'enctype', 100),
      payloadFields: _list(map, 'payload_fields', 80).map((item) {
        if (item is! List ||
            item.length != 2 ||
            item[0] is! String ||
            item[1] is! String ||
            (item[0] as String).length > 80 ||
            (item[1] as String).length > 32768) {
          throw const FormatException('Invalid form payload');
        }
        return [item[0] as String, item[1] as String];
      }).toList(),
      fields: _list(map, 'form_fields_preview', 80).map((item) {
        final field = _object(item);
        return <String, String>{
          'name': _string(field, 'name', 80),
          'label': _string(field, 'label', 200),
          'value': field['sensitive'] == null
              ? _string(field, 'value', 200)
              : '<redacted>',
          if (field['sensitive'] is String)
            'sensitive': _string(field, 'sensitive', 30),
        };
      }).toList(),
    );
  }

  final String effect;
  final String risk;
  final String method;
  final String host;
  final String name;
  final List<Map<String, String>> fields;
  final String actionUrl;
  final String enctype;
  final List<List<String>> payloadFields;
}

class BrowserImageBytes {
  const BrowserImageBytes({
    required this.bytes,
    required this.mimeType,
    required this.viewport,
  });

  final Uint8List bytes;
  final String mimeType;
  final BrowserAxViewport viewport;
}

String _publicUrl(Uri url) => Uri(
  scheme: url.scheme,
  host: url.host,
  port: url.hasPort ? url.port : null,
  path: url.path,
).toString();

Object? cleanBrowserActionDetail(Object? value) {
  if (value is String) {
    return value.length <= 200 ? value : value.substring(0, 200);
  }
  if (value is Map) {
    return {
      for (final key in ['hit', 'coveredBy', 'coveredName'])
        if (value[key] is String)
          key: (value[key] as String).substring(
            0,
            (value[key] as String).length.clamp(0, 200),
          ),
    };
  }
  return null;
}

Map<String, dynamic> _object(Object? payload) {
  final decoded = payload is String ? jsonDecode(payload) : payload;
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('Invalid browser payload');
  }
  return decoded;
}

List<dynamic> _list(Map<String, dynamic> map, String key, int max) {
  final value = map[key];
  if (value is! List || value.length > max) {
    throw FormatException('Invalid $key');
  }
  return value;
}

String _string(Map<String, dynamic> map, String key, int max) {
  final value = map[key];
  if (value is! String || value.length > max) {
    throw FormatException('Invalid $key');
  }
  return value;
}

String? _optionalString(Map<String, dynamic> map, String key, int max) =>
    map[key] == null ? null : _string(map, key, max);

bool _boolean(Map<String, dynamic> map, String key) {
  final value = map[key];
  if (value is! bool) throw FormatException('Invalid $key');
  return value;
}

int _integer(Map<String, dynamic> map, String key, int min, int max) {
  final value = map[key];
  if (value is! int || value < min || value > max) {
    throw FormatException('Invalid $key');
  }
  return value;
}

double _number(Map<String, dynamic> map, String key, double min, double max) {
  final value = map[key];
  if (value is! num || !value.isFinite || value < min || value > max) {
    throw FormatException('Invalid $key');
  }
  return value.toDouble();
}

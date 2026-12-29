import 'dart:convert';
import 'dart:math';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Immutable, run-scoped JavaScript bridge injected before page scripts.
///
/// The bridge name is unpredictable and the property cannot be replaced or
/// removed by page JavaScript. On platforms with native content worlds, the
/// bridge also runs outside the page's JavaScript world.
///
/// - `snapshot(maxChars, maxElements)`: title, visible text, interactive
///   element summaries with stable `data-ubc-id` identifiers.
/// - `forms(maxFields)`: visible form fields with classification signals.
///   Password values never leave the page; other values are bounded.
/// - `submitPayload(id)`: successful form controls for exact submit approval.
///   Password values stay private to the approval digest and masked preview.
/// - `fill(payloadJson)`: applies values by element id. Refuses password,
///   hidden, and file inputs.
/// - `activate(id)`: clicks a control or submits a form.
/// - `linkHref(id)`: resolves an anchor's href for policy checks in Dart.
///
/// Element ids match `^[A-Za-z0-9_.:-]+$` so they survive the service-layer
/// sanitizers.
class BrowserPageBridgeScript {
  BrowserPageBridgeScript({required this.contentWorld, String? bridgeName})
    : bridgeName = bridgeName ?? _randomBridgeName() {
    if (!_validBridgeName.hasMatch(this.bridgeName)) {
      throw ArgumentError.value(
        this.bridgeName,
        'bridgeName',
        'Must contain only ASCII letters, digits, and underscores',
      );
    }
  }

  static final _validBridgeName = RegExp(r'^[A-Za-z0-9_]+$');

  final ContentWorld contentWorld;
  final String bridgeName;

  late final String initializerSource = _browserAgentPageScriptTemplate
      .replaceFirst('__UBC_BRIDGE_KEY__', jsonEncode(bridgeName));

  late final UserScript initialUserScript = UserScript(
    groupName: 'unbound_agent_browser_bridge',
    source: initializerSource,
    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    contentWorld: contentWorld,
    forMainFrameOnly: true,
  );

  String snapshotCall({required int maxTextChars, required int maxElements}) =>
      _call('snapshot', '$maxTextChars,$maxElements');

  String formsCall({required int maxFields}) => _call('forms', '$maxFields');

  String fillCall(Map<String, String> values) =>
      _call('fill', jsonEncode(jsonEncode(values)));

  String activateCall(String elementId) =>
      _call('activate', jsonEncode(elementId));

  String linkHrefCall(String elementId) =>
      _call('linkHref', jsonEncode(elementId));

  String _call(String method, String arguments) {
    final key = jsonEncode(bridgeName);
    return '(function(){var b=window[$key];'
        'if(!b||b.version!==1||!Object.isFrozen(b)){return null;}'
        'return b.$method($arguments);})()';
  }

  static String _randomBridgeName() {
    final random = Random.secure();
    final name = StringBuffer('__ubcAgent_');
    for (var i = 0; i < 16; i++) {
      name.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return name.toString();
  }
}

const _browserAgentPageScriptTemplate = r'''
(function() {
  var bridgeKey = __UBC_BRIDGE_KEY__;
  if (Object.prototype.hasOwnProperty.call(window, bridgeKey)) {
    return false;
  }
  var A = {};
  var counter = 0;
  var SELECTOR =
    'a[href], button, input, select, textarea, form, [role="button"], summary';
  function vis(el) {
    if (!el || el.nodeType !== 1) { return false; }
    if (el.tagName === 'FORM') { return true; }
    if (el.tagName === 'INPUT' && el.type === 'hidden') { return false; }
    var st = window.getComputedStyle(el);
    if (st.display === 'none' || st.visibility === 'hidden') { return false; }
    return el.getClientRects().length > 0;
  }
  function id(el) {
    if (!el.dataset.ubcId) { counter += 1; el.dataset.ubcId = 'e' + counter; }
    return el.dataset.ubcId;
  }
  function clean(t, max) {
    return ('' + (t || '')).replace(/\s+/g, ' ').trim().slice(0, max);
  }
  function labelFor(el) {
    var t = el.getAttribute('aria-label') || '';
    if (!t && el.labels && el.labels.length) { t = el.labels[0].innerText; }
    if (!t && el.id) {
      // Page-controlled ids may contain quotes/backslashes; escape or skip
      // rather than letting querySelector throw and abort the whole walk.
      try {
        var esc = window.CSS && CSS.escape ? CSS.escape(el.id) : null;
        if (esc !== null) {
          var l = document.querySelector('label[for="' + esc + '"]');
          if (l) { t = l.innerText; }
        }
      } catch (e) {}
    }
    if (!t && el.closest) {
      var c = el.closest('label');
      if (c) { t = c.innerText; }
    }
    if (!t) { t = el.getAttribute('placeholder') || ''; }
    if (!t && (el.tagName === 'A' || el.tagName === 'BUTTON' ||
        el.getAttribute('role') === 'button' || el.tagName === 'SUMMARY')) {
      t = el.innerText || el.getAttribute('title') || '';
    }
    if (!t && el.tagName === 'INPUT' &&
        (el.type === 'submit' || el.type === 'button' || el.type === 'reset')) {
      t = el.value || '';
    }
    if (!t) { t = el.getAttribute('name') || ''; }
    return clean(t, 200);
  }
  function kindOf(el) {
    var tag = el.tagName.toLowerCase();
    if (tag === 'a') { return 'link'; }
    if (tag === 'button' || el.getAttribute('role') === 'button' ||
        tag === 'summary') { return 'button'; }
    if (tag === 'input') {
      var t = (el.type || 'text').toLowerCase();
      if (t === 'submit' || t === 'button' || t === 'image' || t === 'reset') {
        return 'button';
      }
      return 'input';
    }
    if (tag === 'select') { return 'select'; }
    if (tag === 'textarea') { return 'textarea'; }
    if (tag === 'form') { return 'form'; }
    return 'other';
  }
  function formIdOf(el) {
    var f = el.form || (el.closest ? el.closest('form') : null);
    return f ? id(f) : null;
  }
  A.snapshot = function(maxChars, maxElements) {
    var els = [];
    var nodes = document.querySelectorAll(SELECTOR);
    for (var i = 0; i < nodes.length && els.length < maxElements; i++) {
      var el = nodes[i];
      try {
      if (!vis(el)) { continue; }
      var entry = {
        id: id(el),
        kind: kindOf(el),
        tag: el.tagName.toLowerCase(),
        label: labelFor(el)
      };
      var type = el.getAttribute('type');
      if (type) { entry.type = clean(type, 40).toLowerCase(); }
      var role = el.getAttribute('role');
      if (role) { entry.role = clean(role, 40); }
      if (el.tagName === 'A' && el.href) { entry.href = '' + el.href; }
      if (el.tagName !== 'FORM') {
        var fid = formIdOf(el);
        if (fid) { entry.formId = fid; }
      }
      if (el.required) { entry.required = true; }
      if (entry.kind === 'input' && entry.type === 'password') {
        entry.sensitive = true;
      }
      els.push(entry);
      } catch (e) { /* skip one broken element, keep the rest */ }
    }
    var text = '';
    try { text = document.body ? document.body.innerText : ''; } catch (e) {}
    var truncated = text.length > maxChars;
    return JSON.stringify({
      title: clean(document.title, 300),
      url: '' + location.href,
      text: truncated ? text.slice(0, maxChars) : text,
      truncated: truncated,
      elements: els
    });
  };
  A.forms = function(maxFields) {
    var out = [];
    var truncated = false;
    var nodes = document.querySelectorAll('input, select, textarea');
    for (var i = 0; i < nodes.length; i++) {
      var el = nodes[i];
      try {
      if (!vis(el)) { continue; }
      if (out.length >= maxFields) { truncated = true; break; }
      var type = ('' + (el.type || '')).toLowerCase();
      var entry = {
        id: id(el),
        kind: kindOf(el),
        tag: el.tagName.toLowerCase(),
        label: labelFor(el)
      };
      if (type) { entry.type = clean(type, 40); }
      var fid = formIdOf(el);
      if (fid) { entry.formId = fid; }
      if (el.required) { entry.required = true; }
      var name = el.getAttribute('name');
      if (name) { entry.name = clean(name, 80); }
      var ac = el.getAttribute('autocomplete');
      if (ac) { entry.autocomplete = clean(ac, 60).toLowerCase(); }
      var hasValue = false;
      try { hasValue = !!(el.value && ('' + el.value).length); } catch (e) {}
      if (hasValue) {
        entry.hasValue = true;
        if (type !== 'password') { entry.value = ('' + el.value).slice(0, 500); }
      }
      out.push(entry);
      } catch (e) { /* skip one broken element, keep the rest */ }
    }
    return JSON.stringify({
      url: '' + location.href,
      fields: out,
      truncated: truncated
    });
  };
  A.submitPayload = function(key) {
    var el = document.querySelector('[data-ubc-id="' + key + '"]');
    var form = el && (el.tagName === 'FORM' ? el : el.form);
    if (!form || !form.isConnected || (el !== form && el.disabled)) {
      return JSON.stringify({ok: false});
    }
    var method = (el.getAttribute('formmethod') || form.getAttribute('method') || 'get').toLowerCase();
    var enctype = (el.getAttribute('formenctype') || form.enctype || 'application/x-www-form-urlencoded').toLowerCase();
    if (method !== 'post' || (enctype !== 'application/x-www-form-urlencoded' &&
        enctype !== 'multipart/form-data')) {
      return JSON.stringify({ok: false});
    }
    var action = el.getAttribute('formaction') || form.getAttribute('action') || location.href;
    var url;
    try {
      var target = new URL(action, location.href);
      target.hash = '';
      url = target.href;
    } catch (e) {
      return JSON.stringify({ok: false});
    }
    var data;
    try { data = el === form ? new FormData(form) : new FormData(form, el); }
    catch (e) { return JSON.stringify({ok: false}); }
    var fields = [];
    var sensitive = [];
    for (var pair of data.entries()) {
      if (typeof pair[1] !== 'string') { return JSON.stringify({ok: false}); }
      fields.push([pair[0], pair[1]]);
      var named = Array.from(form.elements).find(function(control) {
        return control.name === pair[0];
      });
      if (named && ((named.type || '').toLowerCase() === 'password' ||
          /pass(word|code)|secret|credential|api.?key/i.test(pair[0]))) {
        sensitive.push(pair[0]);
      }
    }
    fields.sort(function(a, b) {
      return a[0] < b[0] ? -1 : a[0] > b[0] ? 1 :
        a[1] < b[1] ? -1 : a[1] > b[1] ? 1 : 0;
    });
    return JSON.stringify({ok: true, url: url, method: method,
      enctype: enctype, fields: fields, sensitive: sensitive});
  };
  A.fill = function(payload) {
    var values = JSON.parse(payload);
    var applied = 0;
    var failed = [];
    for (var key in values) {
      if (!Object.prototype.hasOwnProperty.call(values, key)) { continue; }
      var el = document.querySelector('[data-ubc-id="' + key + '"]');
      if (!el || el.disabled || !vis(el)) { failed.push(key); continue; }
      var tag = el.tagName.toLowerCase();
      var type = ('' + (el.type || '')).toLowerCase();
      if (tag === 'input' &&
          (type === 'password' || type === 'hidden' || type === 'file')) {
        failed.push(key);
        continue;
      }
      if (tag !== 'input' && tag !== 'textarea' && tag !== 'select') {
        failed.push(key);
        continue;
      }
      try {
        if (tag === 'select') {
          el.value = values[key];
        } else if (type === 'checkbox' || type === 'radio') {
          el.checked = values[key] === 'true' || values[key] === '1' ||
              values[key] === 'on';
        } else {
          var proto = tag === 'textarea' ?
              window.HTMLTextAreaElement.prototype :
              window.HTMLInputElement.prototype;
          var desc = Object.getOwnPropertyDescriptor(proto, 'value');
          if (desc && desc.set) { desc.set.call(el, values[key]); }
          else { el.value = values[key]; }
        }
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
        applied += 1;
      } catch (e) { failed.push(key); }
    }
    return JSON.stringify({ applied: applied, failed: failed });
  };
  A.activate = function(key) {
    var el = document.querySelector('[data-ubc-id="' + key + '"]');
    if (!el || !vis(el) || el.disabled) {
      return JSON.stringify({ ok: false, reason: 'element_not_found' });
    }
    try {
      if (el.tagName === 'FORM') {
        if (el.requestSubmit) { el.requestSubmit(); } else { el.submit(); }
      } else {
        el.click();
      }
      return JSON.stringify({ ok: true });
    } catch (e) {
      return JSON.stringify({ ok: false, reason: 'activation_failed' });
    }
  };
  A.linkHref = function(key) {
    var el = document.querySelector('[data-ubc-id="' + key + '"]');
    if (!el || el.tagName !== 'A' || !el.href) {
      return JSON.stringify({ ok: false });
    }
    return JSON.stringify({ ok: true, href: '' + el.href });
  };
  Object.defineProperty(A, 'version', {
    value: 1,
    writable: false,
    configurable: false,
    enumerable: true
  });
  Object.freeze(A);
  Object.defineProperty(window, bridgeKey, {
    value: A,
    writable: false,
    configurable: false,
    enumerable: false
  });
  return window[bridgeKey] === A;
})();
''';

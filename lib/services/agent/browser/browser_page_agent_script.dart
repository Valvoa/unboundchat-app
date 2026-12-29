import 'dart:convert';
import 'dart:math';

import 'browser_page_action_script.dart';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// The v2 page model lives in a private JavaScript world where the platform
/// supports one. Refs are never copied into page attributes.
class BrowserPageAgentScript {
  static const absentSentinel = '__ubc_agent_absent__';

  BrowserPageAgentScript({
    required this.contentWorld,
    this.readOnlyActions = false,
    String? bridgeName,
    this.actionModuleSource = '',
  }) : bridgeName = bridgeName ?? _randomName() {
    if (!RegExp(r'^[A-Za-z0-9_]+$').hasMatch(this.bridgeName)) {
      throw ArgumentError.value(bridgeName, 'bridgeName');
    }
  }

  final ContentWorld contentWorld;
  final bool readOnlyActions;
  final String bridgeName;

  /// Wave 2 may define dispatchBrowserAction(input) here; the module shares
  /// private target helpers and never installs page-visible helpers.
  final String actionModuleSource;

  late final String initializerSource = browserPageAgentSource
      .replaceFirst('__UBC_AGENT_KEY__', jsonEncode(bridgeName))
      .replaceFirst(
        '// __UBC_ACTION_MODULE__',
        '$browserPageActionSource\n$actionModuleSource',
      )
      .replaceFirst(
        'const actionsReadOnly = false;',
        'const actionsReadOnly = $readOnlyActions;',
      );

  // Android uses a real native world, not the plugin's DOM-visible iframe.
  String get nativeInitializerSource => initializerSource
      .replaceFirst(
        'const nativeBoundary = false;',
        'const nativeBoundary = true;',
      )
      .replaceFirst(
        'const actionsReadOnly = true;',
        'const actionsReadOnly = false;',
      );

  late final UserScript initialUserScript = UserScript(
    groupName: 'unbound_agent_browser_v2',
    source: initializerSource,
    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    contentWorld: contentWorld,
    forMainFrameOnly: false,
  );

  String call(String method, Map<String, Object?> arguments) {
    if (!RegExp(r'^[A-Za-z][A-Za-z0-9]*$').hasMatch(method)) {
      throw ArgumentError.value(method, 'method');
    }
    final key = jsonEncode(bridgeName);
    final input = jsonEncode(arguments);
    return '(function(){var b=window[$key];'
        'if(!b||b.version!==2||!Object.isFrozen(b))'
        'return "$absentSentinel";'
        'return b.$method($input);})()';
  }

  static String _randomName() {
    final random = Random.secure();
    return '__ubcAx_${List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
  }
}

// Page-reading ideas adapted from browser-use (MIT, Copyright (c) 2024 Gregor Zunic).
// See assets/agent_skills/NOTICE.md for the full notice and pinned source.
// Node tests read this exact source so they exercise the app's shipped script.
const browserPageAgentSource = r'''
(function() {
  const bridgeKey = __UBC_AGENT_KEY__;
  const nativeBoundary = false;
  const actionsReadOnly = false;
  let nativeStopped = false;
  let cancelledThrough = 0;
  const nativeNodes = new WeakMap();
  const nativeEffects = new WeakMap();
  if (Object.prototype.hasOwnProperty.call(window, bridgeKey)) return false;
  const documentBytes = crypto.getRandomValues(new Uint8Array(16));
  const doc = Array.from(documentBytes,
    b => b.toString(16).padStart(2, '0')).join('');
  // Lossless full document identity, encoded compactly for opaque references.
  const refDocument = btoa(String.fromCharCode(...documentBytes))
    .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  const refs = new WeakMap();
  const elements = new Map();
  let nextRef = 0;
  let rev = 0;
  let previous = null;
  const history = new Map();
  let mutationTime = performance.now();
  let dirty = true;
  const uncaught = [];
  const recordError = value => {
    uncaught.push(clean(value,1000));
    if (uncaught.length > 100) uncaught.shift();
  };
  window.addEventListener('error', event => recordError(event.message));
  window.addEventListener('unhandledrejection', event =>
    recordError(event.reason?.message || event.reason || 'Unhandled rejection'));
  const cardNumber = token => {
    const digits = token.replace(/\D/g, '');
    if (digits.length < 13 || digits.length > 19) return false;
    let sum = 0, double = false;
    for (let index = digits.length - 1; index >= 0; index--) {
      let value = Number(digits[index]);
      if (double) { value *= 2; if (value > 9) value -= 9; }
      sum += value;
      double = !double;
    }
    return sum % 10 === 0;
  };
  let secretSignature = null;
  let secretTrie = new Map();
  const wordChar = char => !!char && /[\p{L}\p{N}_]/u.test(char);
  function redactKnown(text) {
    if(!secretTrie.size)return text;
    const parts=[];let start=0,work=0;
    for(let at=0;at<text.length;at++) {
      if(wordChar(text[at-1]))continue;
      let branch=secretTrie,end=at,match=0;
      while(end<text.length && branch.has(text[end])) {
        if(++work>200000)return '<redacted: text budget>';
        branch=branch.get(text[end++]);
        const length=branch.get(null);
        // Long values use a bounded prefix and redact the entire observed
        // extent. A shared prefix may over-redact; it cannot reveal a value.
        if(length && (length>64 || !wordChar(text[end])))match=Math.max(match,Math.min(text.length,at+length));
        if(end-at>=64)break;
      }
      if(match) {parts.push(text.slice(start,at),'<redacted>');at=match-1;start=match;}
    }
    parts.push(text.slice(start));return parts.join('');
  }
  const clean = (value, limit = 200) => {
    if(value===null || value===undefined || value==='')return '';
    let text = String(value ?? '').slice(0,200000);
    text=redactKnown(text);
    text = text
    .replace(/[\u0000-\u001f\u007f\s]+/g, ' ')
    .replace(/\b(?:\d[ -]?){12,18}\d\b/g,
      token => cardNumber(token) ? '<redacted>' : token)
    .trim();
    return text.length > limit ? text.slice(0,Math.max(0,limit-1))+'…' : text;
  };
  let scanCache = null;
  function beginScan() {
    scanCache = {styles:new WeakMap(),rects:new WeakMap(),views:new WeakMap(),
      hits:new WeakMap(),clips:new WeakMap(),hidden:new WeakMap(),texts:new WeakMap(),
      candidates:new WeakMap(),orders:new WeakMap(),siblings:new WeakMap(),roots:[]};
  }
  function styleOf(el) {
    if (!scanCache) return getComputedStyle(el);
    if (!scanCache.styles.has(el)) scanCache.styles.set(el,getComputedStyle(el));
    return scanCache.styles.get(el);
  }
  function rectOf(el) {
    if (!scanCache) return el.getBoundingClientRect();
    if (!scanCache.rects.has(el)) scanCache.rects.set(el,el.getBoundingClientRect());
    return scanCache.rects.get(el);
  }
  const refOf = el => {
    if (!refs.has(el)) {
      // References are opaque and must never identify a different document's
      // element after navigation, even when its local ordinal is reused.
      const ref = 'e' + (++nextRef) + '_' + refDocument;
      refs.set(el, ref);
      elements.set(ref, typeof WeakRef === 'function' ? new WeakRef(el) : el);
    }
    return refs.get(el);
  };
  const resolve = ref => {
    const stored = elements.get(ref);
    const el = stored && (stored.deref ? stored.deref() : stored);
    return el && el.isConnected && refs.get(el) === ref ? el : null;
  };
  const rootOf = el => el.getRootNode && el.getRootNode();
  const labelText = el => {
    if (el.labels) return Array.from(el.labels)
      .map(label => label.textContent).join(' ');
    if (el.id) {
      const root = rootOf(el);
      const labels = root && root.querySelectorAll ? root.querySelectorAll('label[for]') : [];
      for (const label of labels) if (label.htmlFor === el.id) return label.textContent;
    }
    return el.closest?.('label')?.textContent ?? '';
  };
  function nameOf(el, seen = new Set()) {
    if (!el || el.nodeType!==1 || seen.has(el)) return '';
    seen.add(el);
    const labelled = el.getAttribute?.('aria-labelledby');
    if (labelled) {
      const root = rootOf(el);
      const parts = labelled.split(/\s+/).filter(Boolean).map(id => {
        const target = root?.getElementById?.(id) ?? document.getElementById(id);
        return target ? nameOf(target, new Set(seen)) || target.textContent : '';
      });
      const joined = clean(parts.join(' '));
      if (joined) return joined;
    }
    const aria = clean(el.getAttribute?.('aria-label'));
    if (aria) return aria;
    const label = clean(labelText(el));
    if (label) return label;
    const tag = el.localName;
    if (tag === 'svg') return clean(el.getAttribute('aria-label') || el.querySelector?.('title')?.textContent);
    if (tag === 'img') return clean(el.getAttribute('alt') || el.getAttribute('title'));
    if (tag === 'input' && /^(submit|button|reset|image)$/i.test(el.type)) {
      return clean(el.value || el.getAttribute('alt'));
    }
    const role = roleOf(el);
    if (/^(button|link|heading|menuitem|menuitemcheckbox|menuitemradio|checkbox|radio|switch|treeitem|gridcell|option|tab|summary|listitem|cell|columnheader|paragraph|text)$/.test(role)) {
      if (/^(listitem|cell|columnheader)$/.test(role) && Array.from(el.children).some(child=>!inlineChild(child))) return '';
      return clean(readableText(el,{left:2000,naming:true}));
    }
    return clean(el.getAttribute?.('title'));
  }
  function roleOf(el) {
    if (!el || el.nodeType!==1) return '';
    if(el.localName==='label' && el.control)return roleOf(el.control);
    const explicit = clean(el.getAttribute?.('role'), 40).split(' ')[0];
    if (explicit && explicit !== 'presentation' && explicit !== 'none') return explicit;
    const tag = el.localName;
    if (/^h[1-6]$/.test(tag)) return 'heading';
    if (tag === 'a' && el.hasAttribute('href')) return 'link';
    if (tag === 'button') return 'button';
    if (tag === 'textarea' || el.isContentEditable && !parentOf(el)?.isContentEditable) return 'textbox';
    if (tag === 'input') {
      const type = (el.type || 'text').toLowerCase();
      return ({checkbox:'checkbox', radio:'radio', search:'searchbox', number:'spinbutton',
        range:'slider', submit:'button', button:'button', reset:'button', image:'button',
        hidden:'none'})[type] || 'textbox';
    }
    if (tag === 'select') return el.multiple || el.size > 1 ? 'listbox' : 'combobox';
    return ({nav:'navigation', main:'main', header:'banner', footer:'contentinfo',
      aside:'complementary', dialog:'dialog', li:'listitem', ul:'list', ol:'list',
      table:'table', tr:'row', th:'columnheader', td:'cell', option:'option',
      summary:'button', details:'group', optgroup:'group', video:'video', audio:'audio', svg:'img', p:'paragraph', section:'region', form:'form',
      img:el.hasAttribute('alt') ? 'img' : 'none', iframe:'frame'})[tag] || '';
  }
  function interactive(el, role) {
    if (!el || el.nodeType!==1) return false;
    if (el.localName === 'label' && el.control) return viewOf(el.control) === 'hidden' || hitOf(el.control).hit === 'covered';
    if (/^(link|button|textbox|searchbox|spinbutton|slider|checkbox|radio|combobox|listbox|option|tab|menuitem|menuitemcheckbox|menuitemradio|treeitem|gridcell|switch)$/.test(role)) return true;
    if (el.localName === 'summary' || el.isContentEditable && !parentOf(el)?.isContentEditable || ['onclick','onmousedown','onmouseup','onpointerdown','onkeydown'].some(key => el.hasAttribute(key))) return true;
    if (el.tabIndex >= 0 && el.hasAttribute('tabindex')) return true;
    if (el.hasAttribute('aria-controls') || el.hasAttribute('aria-haspopup')) return true;
    if (styleOf(el).cursor === 'pointer' && !el.parentElement?.closest('a,button,input,select,textarea,[role="button"]')) return true;
    return false;
  }
  function frameDocument(el) {
    const child=el.contentDocument;
    // contentDocument is null for a foreign/sandboxed origin. An inherited
    // about:blank/srcdoc origin is same-origin even though location.origin
    // serializes as null; rely on the browser's access check.
    return child;
  }
  const parentOf = el => el.assignedSlot || el.parentElement || el.getRootNode?.()?.host;
  function ancestorClip(el) {
    if (scanCache?.clips.has(el)) return scanCache.clips.get(el);
    const parent=parentOf(el);
    const result=parent ? {...ancestorClip(parent)} :
      {left:-Infinity,right:Infinity,top:-Infinity,bottom:Infinity};
    if (parent) {
      const style=styleOf(parent);
      if (/^(hidden|clip|auto|scroll)$/.test(style.overflowX) || /^(hidden|clip|auto|scroll)$/.test(style.overflowY)) {
        const box=rectOf(parent);
        if (/^(hidden|clip|auto|scroll)$/.test(style.overflowX)) {result.left=Math.max(result.left,box.left);result.right=Math.min(result.right,box.right);}
        if (/^(hidden|clip|auto|scroll)$/.test(style.overflowY)) {result.top=Math.max(result.top,box.top);result.bottom=Math.min(result.bottom,box.bottom);}
      }
    }
    scanCache?.clips.set(el,result);
    return result;
  }
  function hiddenByStyle(el) {
    if (scanCache?.hidden.has(el)) return scanCache.hidden.get(el);
    const style=styleOf(el), parent=parentOf(el);
    const hidden=el.hidden || el.inert || el.getAttribute('aria-hidden')==='true' ||
      style.display==='none' || style.visibility==='hidden' || style.visibility==='collapse' || Number(style.opacity)===0 ||
      !!(parent && hiddenByStyle(parent));
    scanCache?.hidden.set(el,hidden);
    return hidden;
  }
  function clippedRect(el, clipViewport = true) {
    const rect = rectOf(el), view = el.ownerDocument.defaultView || window;
    let left = clipViewport ? Math.max(0,rect.left) : rect.left;
    let top = clipViewport ? Math.max(0,rect.top) : rect.top;
    let right = clipViewport ? Math.min(view.innerWidth,rect.right) : rect.right;
    let bottom = clipViewport ? Math.min(view.innerHeight,rect.bottom) : rect.bottom;
    const clip = ancestorClip(el);
    left=Math.max(left,clip.left);right=Math.min(right,clip.right);
    top=Math.max(top,clip.top);bottom=Math.min(bottom,clip.bottom);
    const frame = view.frameElement;
    if (frame) {
      const outer = rectOf(frame), clip = clippedRect(frame,clipViewport);
      const sx = frame.offsetWidth ? outer.width/frame.offsetWidth : 1;
      const sy = frame.offsetHeight ? outer.height/frame.offsetHeight : 1;
      const x = outer.left+(frame.clientLeft || 0)*sx;
      const y = outer.top+(frame.clientTop || 0)*sy;
      left = Math.max(left,(clip.left-x)/sx); right = Math.min(right,(clip.right-x)/sx);
      top = Math.max(top,(clip.top-y)/sy); bottom = Math.min(bottom,(clip.bottom-y)/sy);
    }
    return {left,top,right,bottom};
  }
  function viewOf(el) {
    if (scanCache?.views.has(el)) return scanCache.views.get(el);
    const view=computeView(el);scanCache?.views.set(el,view);return view;
  }
  function computeView(el) {
    if (hiddenByStyle(el)) return 'hidden';
    const rect = rectOf(el);
    if (rect.width <= 0 || rect.height <= 0) return 'hidden';
    const box = clippedRect(el);
    if (box.right <= box.left || box.bottom <= box.top) return 'offscreen';
    const frame = el.ownerDocument.defaultView?.frameElement;
    if (frame) {
      const outerView = viewOf(frame);
      if (outerView === 'hidden') return 'hidden';
      if (outerView !== 'visible' || hitOf(frame).hit === 'covered') return 'offscreen';
    }
    return 'visible';
  }
  function offscreenReason(el,view) {
    if (view !== 'offscreen') return undefined;
    const frame = el.ownerDocument.defaultView?.frameElement;
    if (frame && hitOf(frame).hit === 'covered') return 'covered';
    const box = clippedRect(el,false);
    return box.right <= box.left || box.bottom <= box.top ? 'clipped' : 'viewport';
  }
  function deepHit(root,x,y) {
    let target = root.elementFromPoint?.(x,y);
    for (let depth = 0; target?.shadowRoot && depth < 20; depth++) {
      const child = target.shadowRoot.elementFromPoint?.(x,y);
      if (!child || child === target) break;
      target = child;
    }
    return target;
  }
  function framePointClear(view,x,y) {
    for (let depth = 0; view?.frameElement && depth < 20; depth++) {
      const frame = view.frameElement, rect = rectOf(frame);
      const sx = frame.offsetWidth ? rect.width/frame.offsetWidth : 1;
      const sy = frame.offsetHeight ? rect.height/frame.offsetHeight : 1;
      x = rect.left+((frame.clientLeft || 0)+x)*sx;
      y = rect.top+((frame.clientTop || 0)+y)*sy;
      const target = deepHit(frame.ownerDocument,x,y);
      if (target !== frame && !frame.contains(target)) return false;
      view = frame.ownerDocument.defaultView;
    }
    return true;
  }
  function hitOf(el) {
    if (scanCache?.hits.has(el)) return scanCache.hits.get(el);
    const result=computeHit(el);scanCache?.hits.set(el,result);return result;
  }
  function computeHit(el) {
    if (viewOf(el) !== 'visible') return {hit:'unknown'};
    const {left,right,top,bottom} = clippedRect(el);
    const points = [[.5,.5],[.2,.2],[.8,.2],[.2,.8],[.8,.8]];
    let covering;
    for (const [px,py] of points) {
      const x = left + (right-left)*px, y = top + (bottom-top)*py;
      const target = deepHit(el.ownerDocument,x,y);
      if (target && (target === el || el.contains(target) || target.shadowRoot?.contains(el)) && framePointClear(el.ownerDocument.defaultView,x,y)) return {hit:'clear',point:{x,y}};
      covering = target || covering;
    }
    const cover = covering?.closest?.('dialog,[role="dialog"],button,[role="button"],aside') || covering;
    return {hit:'covered', ...(cover ? {coveredBy:refOf(cover), coveredName:nameOf(cover)} : {})};
  }
  function scrollOf(el) {
    const style = styleOf(el), page = el === el.ownerDocument.scrollingElement;
    if(!page && !/^(auto|scroll)$/.test(style.overflowX) && !/^(auto|scroll)$/.test(style.overflowY))return null;
    const axis = (size,client,pos,overflow) => {
      if (!page && !/^(auto|scroll)$/.test(overflow) || !Number.isFinite(size) || size <= client + 1) return null;
      const rawMax = Math.max(0,size-client), max=Math.min(10000000,rawMax), rawAt=Number(pos) || 0, at = Math.max(0,Math.min(max,rawAt));
      return {position:at,max,atStart:rawAt <= 1,atEnd:rawAt >= rawMax-1};
    };
    // RTL engines report horizontal displacement as a negative scrollLeft.
    const left=style.direction === 'rtl' ? Math.abs(el.scrollLeft) : el.scrollLeft;
    const x = axis(el.scrollWidth,el.clientWidth,left,style.overflowX);
    const y = axis(el.scrollHeight,el.clientHeight,el.scrollTop,style.overflowY);
    return x || y ? {x,y} : null;
  }
  function descriptionOf(el) {
    const ids = el.getAttribute('aria-describedby') || '';
    if (!ids) return clean(el.getAttribute('aria-description'));
    const root = rootOf(el);
    return clean(ids.split(/\s+/).slice(0,20).map(id =>
      readableText(root?.getElementById?.(id) || el.ownerDocument.getElementById?.(id))).join(' '));
  }
  function editingRoot(el) {
    let root = el;
    for (let depth=0; root.isContentEditable && parentOf(root)?.isContentEditable && depth<100; depth++) root=parentOf(root);
    return root;
  }
  function sensitivity(el, name) {
    if (!/^(input|textarea|select)$/.test(el.localName) && !el.isContentEditable) return null;
    const norm=value=>String(value || '').toLowerCase().replace(/[_\-.]+/g,' ').replace(/\s+/g,' ').trim();
    const type=norm(el.type), auto=String(el.autocomplete || '').toLowerCase().trim();
    const owner=el.isContentEditable ? editingRoot(el) : el;
    const signal=[el.name,auto,name,owner.getAttribute('aria-label'),labelText(owner)].map(norm).join(' ');
    const matches=terms=>terms.some(term=>signal.includes(norm(term)));
    if(type==='password' || matches(['password','passwd','passphrase','pwd']))return 'credential';
    if(auto.startsWith('cc-') || matches(['card number','cardnumber','card_number','credit card','creditcard','cvv','cvc','card verification','expiry','iban','account number','routing number']))return 'payment';
    if(auto==='one-time-code' || matches(['one-time','one time code','otp','totp','2fa','mfa','verification code','security code','auth code']))return 'otp';
    if(matches(['ssn','social security','passport','national id','nationalid','tax id','taxpayer','driver license','drivers license','personal identification number','oib']))return 'government_id';
    if(type==='email' || type==='tel' || ['email','tel','tel-national','name','given-name','additional-name','family-name','honorific-prefix','honorific-suffix','nickname','street-address','address-line1','address-line2','address-line3','address-level1','address-level2','address-level3','address-level4','country','country-name','postal-code','bday','bday-day','bday-month','bday-year','sex','organization'].includes(auto) ||
      matches(['email','e-mail','phone','telephone','mobile','first name','firstname','last name','lastname','full name','fullname','address','street','postal','zip code','zipcode','city','birth','dob']))return 'personal';
    return null;
  }
  function candidateOf(el) {
    if(scanCache?.candidates.has(el))return scanCache.candidates.get(el);
    const role=roleOf(el),actionable=interactive(el,role),scroll=scrollOf(el);
    const result={role,actionable,scroll};scanCache?.candidates.set(el,result);return result;
  }
  function nodeOf(el, depth, parent, interactiveOnly = false) {
    if (!el) return null;
    const candidate=candidateOf(el);
    const {role,actionable,scroll}=candidate;
    const important = actionable || /^(banner|main|navigation|contentinfo|complementary|heading|dialog|list|listitem|table|row|cell|columnheader|paragraph|img|form|region|frame|tabpanel|menu|group|video|audio)$/.test(role);
    if ((!important || interactiveOnly && !actionable) && !scroll) return null;
    if (el.localName === 'option') return null;
    const control=el.localName==='label' && el.control ? el.control : el;
    const name = nameOf(el) || (control !== el ? clean(readableText(el)) : '');
    const view = viewOf(el);
    if (view === 'hidden' && (!actionable || Array.from(el.labels || []).some(label=>viewOf(label)==='visible' && interactive(label,roleOf(label))))) return null;
    const node = {ref:refOf(el),role:role || 'generic',name,depth,parent,view,offscreenReason:offscreenReason(el,view)};
    if (scroll) node.scroll = scroll;
    if (nativeBoundary) node.nativeMainFrame = el.ownerDocument === document;
    if (actionable) {
      node.actionable = true;
      Object.assign(node, hitOf(el));
      if (el.disabled || el.getAttribute('aria-disabled') === 'true') node.disabled = true;
    }
    if (!actionable && /^(paragraph|heading|text|img|cell|columnheader)$/.test(role)) Object.assign(node,hitOf(el));
    Object.assign(node, controlState(control,role,name));
    if (role === 'heading') {
      const level=Number(el.localName.slice(1)) || Number(el.getAttribute('aria-level')) || 2;
      // Page supplied levels must not size an extraction array without a bound.
      node.level=Math.max(1,Math.min(6,Number.isFinite(level)?Math.trunc(level):2));
    }
    const hint = clean(el.getAttribute('placeholder'));
    if (hint) node.hint = hint;
    if (el.localName === 'svg' && /search|find/i.test(name)) node.heuristic = 'search_icon';
    const sensitive = sensitivity(control, name);
    if (sensitive) node.sensitive = sensitive;
    if (el.localName === 'input' || el.localName === 'textarea' || el.localName === 'select') {
      node.inputType = clean(el.type, 30);
      node.fieldName = clean(el.name, 100);
      node.autocomplete = clean(el.autocomplete, 100);
    }
    if (role === 'textbox' || role === 'searchbox' || role === 'combobox' || role === 'spinbutton' || role === 'slider') {
      const value = el.isContentEditable ? el.textContent : el.value;
      if (value) node.value = sensitive ? '<redacted>' : clean(value, 300);
    }
    if (control !== el || /^(checkbox|radio|switch|menuitemcheckbox|menuitemradio)$/.test(role)) {
      if (typeof control.checked === 'boolean') node.checked = control.checked;
      else if (el.getAttribute('aria-checked') !== null) node.checked = el.getAttribute('aria-checked') === 'true';
    }
    if (el.localName === 'iframe') {
      try { node.origin = new URL(el.src || location.href, location.href).origin; } catch (error) { node.origin = ''; }
      try {
        const child = frameDocument(el);
        node.opaque = !child;
        if (child?.scrollingElement) node.moreBelow = Math.max(0,child.scrollingElement.scrollHeight-child.scrollingElement.clientHeight-child.scrollingElement.scrollTop);
      } catch (error) { node.opaque = true; }
    }
    return node;
  }
  // Old supported WebViews reject this optional selector with SyntaxError.
  const supportsUserInvalid = window.CSS?.supports?.('selector(:user-invalid)') === true;
  function controlState(el,role,name) {
    const state = {};
    for (const key of ['selected','expanded','pressed','invalid','valuenow','valuetext','current']) {
      const value = el.getAttribute('aria-'+key);
      if (value !== null) state[key === 'checked' ? 'checkedState' : key] =
        key === 'selected' || key === 'expanded' ? value === 'true' : clean(value,30);
    }
    if (el.localName === 'option') { state.selected = !!el.selected; state.disabled = !!(el.disabled || el.parentElement?.disabled); }
    if (el.localName === 'details') state.expanded = !!el.open;
    if (el.disabled || el.matches?.(':disabled') || el.getAttribute('aria-disabled') === 'true') state.disabled = true;
    if (el.required || el.getAttribute('aria-required') === 'true') state.required = true;
    if (el.readOnly || el.getAttribute('aria-readonly') === 'true') state.readOnly = true;
    if (supportsUserInvalid && el.matches?.(':user-invalid')) state.invalid = 'true';
    if (state.invalid === 'true' && el.validationMessage) state.validationMessage=clean(el.validationMessage);
    if (el.indeterminate || el.getAttribute('aria-checked')==='mixed') state.checkedState = 'mixed';
    const description = descriptionOf(el);
    if (description) state.description = description;
    const format = {date:'YYYY-MM-DD',time:'HH:MM[:SS]',month:'YYYY-MM',week:'YYYY-Www',
      'datetime-local':'YYYY-MM-DDTHH:MM[:SS]'}[el.type];
    if (format) state.format = format;
    for (const key of ['min','max','step']) {
      const value = clean(el.getAttribute(key),80);
      if (value) state[key] = value;
    }
    if (el.localName === 'select' && !sensitivity(el,name)) {
      const expanded=el === el.ownerDocument.activeElement || el.getAttribute('aria-expanded')==='true';
      state.options = Array.from(el.options || []).slice(0,expanded ? 20 : 4).map(option => ({
        label:clean(option.label),selected:!!option.selected,
        disabled:!!(option.disabled || option.parentElement?.disabled)}));
      state.optionsCount = el.options.length;
    }
    if (/^(button|link)$/.test(role)) {
      const hint = clean(el.getAttribute('rel') || name).toLowerCase();
      if (/^(next|previous|prev|first|last|suivant|siguiente|weiter|sljedeća|prethodna)( page)?$/.test(hint)) state.pagination = hint.split(' ')[0];
      if (/\bnext\b/.test(el.getAttribute('rel') || '')) state.pagination = 'next';
      if (/\bprev\b/.test(el.getAttribute('rel') || '')) state.pagination = 'prev';
      if (/^[0-9]{1,4}$/.test(hint) && /pagin|pages/i.test(el.closest('nav,[role="navigation"]')?.getAttribute('aria-label') || '')) state.pagination = 'page_number';
    }
    const raw = scanCache?.texts.get(el) || ''; 
    if (raw.length > 200) state.textClipped = true;
    return state;
  }
  // Text pages prioritize what the agent can see. The public nodes array
  // keeps composed document order so scrolling cannot reorder page identity.
  function orderedNodes(nodes) {
    const parents=new Map(nodes.map(node=>[node.ref,node.parent]));
    const main=nodes.find(node=>node.role==='main');
    const inMain=node=>{
      let ref=node.ref;
      for(let depth=0;ref && depth<100;depth++) {
        if(ref===main?.ref)return true;
        ref=parents.get(ref);
      }
      return false;
    };
    return nodes.map((node,index)=>({node,index,
      rank:node.view==='visible' ? inMain(node) ? 0 : 1 : node.view==='offscreen' ? 2 : 3}))
      .sort((a,b)=>a.rank-b.rank || a.index-b.index);
  }
  function render(nodes, maxChars, offset) {
    const ranked=orderedNodes(nodes);
    const lines = ranked.map(({node}) => {
      const pad = Array(Math.min(node.depth, 12) + 1).join('  ');
      let line = `${pad}${node.newState ? '*' : '-'} ${node.role}`;
      if (node.name) line += ` ${JSON.stringify(node.name)}`;
      if (node.actionable || node.scroll) line += ` [ref=${node.ref}]`;
      if (node.level) line += ` [level=${node.level}]`;
      if (node.hint) line += ` hint=${JSON.stringify(node.hint)}`;
      if (node.heuristic) line += ` hint=${node.heuristic}`;
      if (node.value) line += ` value=${JSON.stringify(node.value)}`;
      for (const key of ['checked','checkedState','selected','expanded','pressed','disabled','required','readOnly','invalid','description','format','min','max','step','pagination','options','optionsCount','valuenow','valuetext','current','validationMessage']) {
        if (node[key] !== undefined && !(key === 'checked' && node.checkedState !== undefined)) line += ` ${key}=${JSON.stringify(node[key])}`;
      }
      if (node.scroll) for(const axis of ['x','y']) if(node.scroll[axis]) line += ` scroll_${axis}=${node.scroll[axis].position}/${node.scroll[axis].max}`;
      if (node.textClipped) line += ' (text clipped)';
      if (node.sensitive) line += ` sensitive=${node.sensitive}`;
      if (node.view !== 'visible') line += ` (${node.view})`;
      if (node.hit === 'covered') line += ` (covered by ${JSON.stringify(node.coveredName || node.coveredBy || 'another element')})`;
      if (node.moreBelow > 0) line += ` (${node.moreBelow}px more below in frame)`;
      if (node.opaque) line += ' (opaque)';
      if (node.opaqueShadow) line += ' (opaque shadow)';
      return line;
    });
    let start = Math.max(0, offset || 0), size = 0, end = start;
    while (end < lines.length && size + lines[end].length + 1 <= maxChars) size += lines[end++].length + 1;
    if (end === start && end < lines.length) {
      lines[end] = lines[end].slice(0,Math.max(0,maxChars-17))+'… (line clipped)';
      end++;
    }
    return {text:lines.slice(start,end).join('\n'), truncated:end < lines.length,
      offset:start, nextOffset:end < lines.length ? end : null};
  }
  // Slots describe the rendered tree. A Set prevents assigned nodes from
  // becoming a second target through their light-DOM parent.
  function composedChildren(el, elementsOnly = false) {
    if (el.localName === 'slot') {
      const assigned = el.assignedNodes?.({flatten:true});
      if (assigned?.length) return elementsOnly ? assigned.filter(child=>child.nodeType===1) : assigned;
    }
    if(elementsOnly)return (el.shadowRoot || el).children || [];
    return el.shadowRoot ? el.shadowRoot.childNodes || el.shadowRoot.children :
      el.childNodes || el.children || [];
  }
  function inlineChild(el) {
    if (el.nodeType===3) return true;
    if (el.localName==='label' && el.control) return false;
    if (el.nodeType!==1 || el.shadowRoot || el.localName==='slot' ||
        /^(script|style|noscript|template|input|textarea|select|option|img|svg|br|iframe|video|audio)$/.test(el.localName) ||
        interactive(el,roleOf(el)) || el.querySelector('input,textarea,select,button,a[href],[role],[tabindex],[onclick],[onmousedown],[onmouseup],[onpointerdown],[onkeydown],[contenteditable],slot,iframe,table,ul,ol,p,h1,h2,h3,h4,h5,h6')) return false;
    return /^(inline|inline-block|contents)$/.test(styleOf(el).display) &&
      !/^(listitem|cell|columnheader|heading|paragraph)$/.test(roleOf(el));
  }
  function readableText(el, budget = {left:2000}, owner = el) {
    if (!el || budget.left-- <= 0) return '';
    if (el.nodeType===3) return el.nodeValue || '';
    if (el.nodeType!==1) return '';
    if (el !== owner && interactive(el,roleOf(el))) return '';
    if (/^(script|style|noscript|template|input|textarea|select|option)$/.test(el.localName) ||
        el.hidden || el.getAttribute?.('aria-hidden') === 'true' ||
        el.isContentEditable && sensitivity(el,el.getAttribute('aria-label'))) return '';
    if (el.nodeType===1 && hiddenByStyle(el)) return '';
    if (budget.naming && el.localName==='img') return el.getAttribute('alt') || '';
    if (!budget.naming && scanCache?.texts.has(el)) return scanCache.texts.get(el);
    let text='';
    for(const child of composedChildren(el)) {
      if (budget.left<=0) {text+='…';break;}
      text+=readableText(child,budget,owner);
    }
    if (!budget.naming && scanCache) scanCache.texts.set(el,text);
    return text;
  }
  function collectSecrets() {
    beginScan();
    const found=new Map(),pending=[document],seen=new Set();
    while(pending.length) {
      const root=pending.pop();if(!root || seen.has(root))continue;seen.add(root);scanCache.roots.push(root);
      // Query fields first: ordinary element count must never blank a page.
      for(const el of root.querySelectorAll('input,textarea,select,[contenteditable]')) {
        const kind=sensitivity(el,el.getAttribute('aria-label') || labelText(el));
        if(!kind)continue;
        const value=String(el.isContentEditable ? el.textContent : el.value || '');
        if(!value || value==='<redacted>' || kind==='personal' && value.length<4)continue;
        const prefix=value.slice(0,64);found.set(prefix,Math.max(found.get(prefix) || 0,value.length));
      }
      for(const el of root.querySelectorAll('*')) {
        if(el.shadowRoot)pending.push(el.shadowRoot);
        if(el.localName==='iframe') {
          try {if(frameDocument(el))pending.push(frameDocument(el));}
          catch(error) { /* Opaque frames contribute no fields or readable text. */ }
        }
      }
    }
    const entries=Array.from(found).sort((a,b)=>a[0].localeCompare(b[0]));
    const signature=JSON.stringify(entries);
    if(secretSignature!==null && signature!==secretSignature)markDirty();
    secretSignature=signature;
    secretTrie=new Map();
    for(const [prefix,length] of entries) {
      let branch=secretTrie;
      for(let i=0;i<prefix.length;i++) {const char=prefix[i];if(!branch.has(char))branch.set(char,new Map());branch=branch.get(char);}
      branch.set(null,length);
    }
    return true;
  }
  let overlayEpoch=-1,overlayCandidates=[];
  function overlaySeeds(scope,includeFrames) {
    if(overlayEpoch!==mutationEpoch) {
      overlayCandidates=[];
      // Privacy already enumerates reachable roots. Reuse those roots without
      // entering a foreign document or guessing a closed shadow's contents.
      const accepted=new Set();
      const add=el=>{
        let owner=el;
        for(let depth=0;owner && depth<100;depth++)owner=parentOf(owner) || owner.ownerDocument?.defaultView?.frameElement;
        if(owner)return;
        if(overlayCandidates.length<64 && !accepted.has(el) && viewOf(el)==='visible') {
          accepted.add(el);overlayCandidates.push(el);
        }
      };
      // Modal controls take the reserved slots before ordinary fixed chrome.
      for(const root of scanCache.roots)for(const el of root.querySelectorAll('dialog[open],[aria-modal="true"],[role="dialog"],[role="alertdialog"]'))add(el);
      roots:for(const root of scanCache.roots)for(const el of root.querySelectorAll('*')) {
        if(overlayCandidates.length===64)break roots;
        if(/^(fixed|sticky)$/.test(styleOf(el).position))add(el);
      }
      overlayEpoch=mutationEpoch;
    }
    const seeds=[];
    for(const el of overlayCandidates) {
      if(!el.isConnected || !includeFrames && el.ownerDocument!==scope.ownerDocument)continue;
      let ancestor=el;
      for(let depth=0;ancestor && ancestor!==scope && depth<100;depth++)ancestor=parentOf(ancestor) || ancestor.ownerDocument?.defaultView?.frameElement;
      if(ancestor!==scope || viewOf(el)!=='visible')continue;
      seeds.push(el);if(seeds.length===64)break;
    }
    return seeds;
  }
  function documentOrder(el) {
    if(scanCache.orders.has(el))return scanCache.orders.get(el);
    const parent=parentOf(el) || el.ownerDocument?.defaultView?.frameElement;
    let order=[];
    if(parent) {
      if(!scanCache.siblings.has(parent)) {
        const indexes=new WeakMap();let index=0;
        for(const child of composedChildren(parent))indexes.set(child,index++);
        scanCache.siblings.set(parent,indexes);
      }
      order=[...documentOrder(parent),scanCache.siblings.get(parent).get(el) ?? 0];
    }
    scanCache.orders.set(el,order);return order;
  }
  function compareElements(a,b) {
    const left=documentOrder(a),right=documentOrder(b);
    for(let i=0;i<Math.min(left.length,right.length);i++)if(left[i]!==right[i])return left[i]-right[i];
    return left.length-right.length;
  }
  function priorityRect(el,interactiveOnly) {
    if(!interactiveOnly)return rectOf(el);
    const candidate=candidateOf(el);
    if(candidate.actionable || candidate.scroll || el.shadowRoot || /^(slot|iframe)$/.test(el.localName))return rectOf(el);
    const children=el.children || [];
    if(children.length>8)return rectOf(el);
    let box=null;
    // Direct controls already need rectangles. Their union selects a simple
    // wrapper without reading its rectangle or losing a nested visible target.
    for(const child of children) {
      const candidate=candidateOf(child);
      if(!candidate.actionable && !candidate.scroll) {
        if(child.children?.length || child.shadowRoot || /^(slot|iframe)$/.test(child.localName))return rectOf(el);
        continue;
      }
      const rect=rectOf(child);
      if(rect.right<=rect.left || rect.bottom<=rect.top)continue;
      box=box ? {left:Math.min(box.left,rect.left),right:Math.max(box.right,rect.right),
        top:Math.min(box.top,rect.top),bottom:Math.max(box.bottom,rect.bottom)} : rect;
    }
    return box;
  }
  const readRuns = new WeakMap();
  function walk(scope, interactiveOnly, includeFrames, resumed = null, refresh = false) {
    const output=[],frames=[],containers=[];
    const pageRoot=!resumed && scope===document.body && document.scrollingElement!==scope ? nodeOf(document.scrollingElement,0,null,true) : null;
    if(pageRoot?.scroll){output.push(pageRoot);containers.push(pageRoot.ref);}
    const state=resumed || {pending:[{el:scope,depth:0,parent:null,textOwned:false}],seen:new Set(),inlineSeen:new Set(),emitted:new Set(),positions:new WeakMap(),total:0};
    if(refresh && resumed)state.pending=[{el:scope,depth:0,parent:null,textOwned:false}];
    if(!resumed)for(const el of overlaySeeds(scope,includeFrames).reverse()) {
      const ancestors=[];let ancestor=parentOf(el);
      for(let depth=0;ancestor && ancestor!==scope && depth<100;depth++) {ancestors.unshift(ancestor);ancestor=parentOf(ancestor) || ancestor.ownerDocument?.defaultView?.frameElement;}
      let depth=0,parent=null;
      for(const owner of [scope,...ancestors]) {
        const node=nodeOf(owner,depth,parent,interactiveOnly);
        if(node){parent=node.ref;if(owner!==owner.ownerDocument.scrollingElement)depth++;}
      }
      state.pending.push({el,depth,parent,textOwned:false});
    }
    // Bound observation content by work, never CPU speed. The platform read
    // owner enforces its overall deadline and reports a timeout independently.
    // Continuations retain unvisited work when a deterministic ceiling is hit.
    // Visible siblings go first so a safety cut retains targets.
    let work=0;
    while(state.pending.length && work<30000 && output.length<3000 && state.total<100000) {
      const item=state.pending.pop(),{el,depth,parent,textOwned,run:ownedRun}=item;
      if(ownedRun) {
        if(state.emitted.has(ownedRun[0]))continue;
        for(const child of ownedRun)state.inlineSeen.add(child);
        state.emitted.add(ownedRun[0]);
        work++;
        const raw=ownedRun.map(child=>readableText(child)).join(''),text=clean(raw);
        if(text) {
          const anchor=ownedRun[0], owner=anchor.nodeType===3 ? anchor.parentElement : anchor;
          readRuns.set(anchor,raw);
          const view=viewOf(owner);
          if(view!=='hidden')output.push({ref:refOf(anchor),role:'text',name:text,depth,parent,view,
            offscreenReason:offscreenReason(owner,view),textClipped:raw.length>200,...hitOf(owner)});
        }
        continue;
      }
      if(!el || !el.isConnected)continue;
      const already=state.seen.has(el);
      if(!already){state.seen.add(el);state.total++;}
      work++;
      if(el.nodeType!==1 || depth>100 || /^(script|style|noscript|template|option)$/.test(el.localName))continue;
      if(el.isContentEditable && editingRoot(el)!==el && sensitivity(el,el.getAttribute('aria-label')))continue;
      observeRoot(el.shadowRoot);
      let node=already ? state.positions.get(el)?.node : nodeOf(el,depth,parent,interactiveOnly);
      if(textOwned && node && !node.actionable && !node.scroll && /^(paragraph|heading|listitem|cell|columnheader|text|img)$/.test(node.role))node=null;
      const nextParent=node ? node.ref : parent,nextDepth=node && el!==el.ownerDocument.scrollingElement ? depth+1 : depth;
      if(node && !state.emitted.has(el)) {
        state.emitted.add(el);output.push(node);
        if(node.role==='frame')frames.push({ref:node.ref,origin:node.origin,opaque:!!node.opaque});
        if(node.scroll && containers.length<200)containers.push(node.ref);
      }
      const owns=!interactiveOnly && (textOwned || el.localName==='label' && !!el.control || !!node?.sensitive || node?.role==='textbox' && !!node.value ||
        !!node?.name && /^(paragraph|heading|listitem|cell|columnheader|button|link|option|checkbox|radio|switch|treeitem|gridcell|menuitem.*)$/.test(node.role) &&
        !(/^(listitem|cell|columnheader)$/.test(node.role) && Array.from(el.children).some(child=>!inlineChild(child))));
      if(node)state.positions.set(el,{node});
      const items=[];
      if(interactiveOnly) {
        for(const child of composedChildren(el,true))if(child.nodeType===1)items.push({el:child,depth:nextDepth,parent:nextParent,textOwned:false});
      } else {
        let run=[];
        const flush=()=>{if(run.length){items.push({run,depth:nextDepth,parent:nextParent});run=[];}};
        for(const child of composedChildren(el)) {
          if(!owns && (state.inlineSeen.has(child) || inlineChild(child)))run.push(child);
          else {flush();items.push({el:child,depth:nextDepth,parent:nextParent,textOwned:owns});}
        }
        flush();
      }
      if(includeFrames && el.localName==='iframe') {
        try {if(frameDocument(el)){observeRoot(frameDocument(el));items.push({el:frameDocument(el).body,depth:nextDepth,parent:nextParent,textOwned:false});}}
        catch(error){if(node)node.opaque=true;}
      }
      const visible=[],wrappers=[],outside=[];
      for(const item of items) {
        const target=item.el || item.run?.[0]?.parentElement;
        const box=target?.nodeType===1 ? priorityRect(target,interactiveOnly) : null;
        if(interactiveOnly && !box){wrappers.push(item);continue;}
        const view=target?.ownerDocument?.defaultView || window;
        (box && box.bottom>box.top && box.right>box.left && box.bottom>0 && box.top<view.innerHeight && box.right>0 && box.left<view.innerWidth ? visible : outside).push(item);
      }
      for(const group of [outside,wrappers,visible])for(let index=group.length-1;index>=0;index--)state.pending.push(group[index]);
    }
    // Selection favours the viewport; published facts always follow the page.
    output.sort((a,b)=>compareElements(resolve(a.ref),resolve(b.ref)));
    const order=new Map(output.map((node,index)=>[node.ref,index]));
    frames.sort((a,b)=>order.get(a.ref)-order.get(b.ref));
    containers.sort((a,b)=>order.get(a)-order.get(b));
    return {nodes:output,frames:frames.slice(0,200),scrollRoots:containers,
      scanLimited:state.pending.length>0,work,scanExhausted:state.total>=100000,resume:state.pending.length ? state : null};
  }
  let mutationEpoch = 0;
  const markDirty = () => {dirty = true; mutationEpoch++; mutationTime = performance.now();};
  const observer = new MutationObserver(markDirty);
  for (const type of ['input','change','scroll']) document.addEventListener?.(type,markDirty,true);
  const observedRoots = new Map();
  const rootEvents = ['slotchange','input','change','scroll'];
  function releaseRoot(root,watcher) {
    watcher.disconnect();
    for(const type of rootEvents)root.removeEventListener?.(type,markDirty,true);
  }
  function observeRoot(root) {
    if (!root || observedRoots.has(root)) return;
    const watcher = new MutationObserver(markDirty);
    watcher.observe(root,{subtree:true,childList:true,attributes:true,characterData:true});
    observedRoots.set(root,watcher);
    for (const type of rootEvents) root.addEventListener?.(type,markDirty,true);
  }
  function observe() {
    if (document.documentElement) observer.observe(document.documentElement,
      {subtree:true, childList:true, attributes:true, characterData:true});
    else setTimeout(observe, 0);
  }
  observe();
  window.addEventListener('pagehide',() => {
    observer.disconnect();
    for (const [root,watcher] of observedRoots) releaseRoot(root,watcher);
    observedRoots.clear();
  });
  window.addEventListener('pageshow',() => {
    if (!nativeStopped) { markDirty(); observe(); }
  });
  async function settle(timeout = 6000) {
    const started = performance.now();
    // A pending navigation can suspend frames before retiring this document.
    // The deadline must cover that wait too, or a dispatched action can hang.
    const frameReady=await new Promise(resolve => {
      const timer=setTimeout(()=>resolve(false),timeout);
      requestAnimationFrame(()=>{clearTimeout(timer);resolve(true);});
    });
    if(!frameReady)return false;
    while (performance.now() - mutationTime < 400) {
      if (performance.now() - started >= timeout) return false;
      // The last poll must not add another whole interval to the quiet window.
      const remaining=400-(performance.now()-mutationTime);
      await new Promise(resolve => setTimeout(resolve,Math.max(1,Math.min(50,remaining))));
    }
    return true;
  }
  async function waitStable() {
    mutationTime = performance.now();
    return settle();
  }
  function meaningfulNode(node) {
    const {ref,parent,depth,newState,point,hit,view,offscreenReason,coveredBy,coveredName,scroll,...facts}=node;
    return JSON.stringify(facts);
  }
  function contentSignal(nodes,scope) {
    // Revision and ref ordinals do not describe progress. Only redacted facts do.
    const facts = nodes.map(({ref,parent,depth,newState,coveredBy,point,...facts}) => facts);
    const text = JSON.stringify([location.href.split(/[?#]/)[0],scope,scrollX,scrollY,facts]);
    let hash = 2166136261;
    for (let i = 0; i < text.length; i++) hash = Math.imul(hash ^ text.charCodeAt(i),16777619);
    return (hash >>> 0).toString(16).padStart(8,'0');
  }
  function emptySnapshot(reason) {
    return {error:reason === 'stale_continuation' ? 'STALE_CONTINUATION' : undefined,doc,rev:++rev,url:location.href,title:'',nodes:[],frames:[],scrollRoots:[],
      viewport:{w:innerWidth,h:innerHeight,dpr:devicePixelRatio,scrollX,scrollY,scrollHeight:0},
      text:`(scan limit: ${reason})`,truncated:true,offset:0,nextOffset:null,
      incomplete:true,scanLimited:true,scanExhausted:true,continuation:null};
  }
  function drainMutations() {
    if (observer.takeRecords?.().length) markDirty();
    for (const watcher of observedRoots.values()) if (watcher.takeRecords?.().length) markDirty();
  }
  function snapshot(options = {}) {
    drainMutations();
    for (const [root,watcher] of observedRoots) {
      const owner = root.host || root.defaultView?.frameElement;
      if (owner && !owner.isConnected) { releaseRoot(root,watcher); observedRoots.delete(root); }
    }
    const privacyComplete = collectSecrets();
    if (!privacyComplete) return emptySnapshot('privacy_scan_limit');
    const maxChars = Math.max(200, Math.min(50000, Number(options.max_chars) || 12000));
    let offset = Math.max(0, Math.min(3000, Number(options.offset) || 0));
    const scope = options.scope_ref ? resolve(options.scope_ref) : document.body;
    if (!scope) return {error:'STALE_REF', doc, rev};
    const scopeKey = [options.scope_ref || '',!!options.interactive_only,options.include_frames !== false].join('|');
    let cached=null,resumed=null,saved=null,pageChanged=false;
    if(options.continuation) {
      const token=options.continuation;saved=history.get(token.rev);
      if(!saved || token.doc!==doc || token.scope!==scopeKey || saved.scope!==scopeKey ||
          saved.secrets!==secretSignature || token.offset!==saved.nextOffset)return emptySnapshot('stale_continuation');
      pageChanged=saved.pageChanged || saved.epoch!==mutationEpoch;
      if(token.offset!==null) {offset=token.offset;if(!pageChanged)cached=saved.walked;}
      else resumed=saved.walked.resume;
    } else if(offset>0) {
      saved=previous;
      if(!saved || saved.scope!==scopeKey || saved.secrets!==secretSignature)return emptySnapshot('stale_continuation');
      pageChanged=saved.pageChanged || saved.epoch!==mutationEpoch;
      if(!pageChanged)cached=saved.walked;
    }
    const walked=cached || walk(scope,!!options.interactive_only,options.include_frames!==false,resumed,pageChanged);
    if(pageChanged && offset>0 && saved) {
      const cursor=orderedNodes(saved.walked.nodes)[offset-1]?.node.ref;
      const index=orderedNodes(walked.nodes).findIndex(({node})=>node.ref===cursor);
      if(index>=0)offset=index+1;
    }
    let nativeActive = null, nativeScroll = null;
    if (nativeBoundary) {
      const formCache = new WeakMap();
      const retain = (el, node) => {
        if (!el || !node) return;
        nativeNodes.set(el, {role:node.role, name:node.name, sensitive:node.sensitive || null});
        if (node.actionable) nativeEffects.set(el, {
          click:effectSignature(effectOf({ref:node.ref,action:'click'},formCache),false),
          enter:effectSignature(effectOf({ref:node.ref,action:'press',key:'Enter'},formCache),false)});
      };
      for (const node of walked.nodes) retain(resolve(node.ref),node);
      const special = el => el ? nodeOf(el,0,null) || {ref:refOf(el),role:roleOf(el) || 'generic',
        name:nameOf(el),nativeMainFrame:el.ownerDocument === document} : null;
      nativeActive = special(document.activeElement);
      nativeScroll = special(document.scrollingElement);
      retain(document.activeElement,nativeActive);
      retain(document.scrollingElement,nativeScroll);
    }
    const current = new Map(walked.nodes.map(node => [node.ref, JSON.stringify({...node,newState:undefined})]));
    const candidate = history.get(Number(options.since));
    const old = candidate?.scope === scopeKey || options.actionChanges ? candidate : null;
    if (old && !cached && !resumed) for (const node of walked.nodes) node.newState = !old.nodes.has(node.ref);
    const rendering = render(walked.nodes,maxChars-(walked.scanLimited ? 50 : 0),offset);
    if (walked.scanLimited) rendering.text += '\n(scan limit; use continuation for more content)';
    rev += 1;
    const sourceSnapshotRev=cached || resumed ? saved.sourceSnapshotRev : rev;
    previous = {rev,sourceSnapshotRev,nodes:current,pageChanged,scope:scopeKey,epoch:mutationEpoch,secrets:secretSignature,walked,nextOffset:rendering.nextOffset};
    history.set(rev,previous);
    while (history.size > 5) history.delete(history.keys().next().value);
    dirty = false;
    const result = {doc, rev, url:location.href, title:clean(document.title,300),
      ...(nativeBoundary ? {nativeActive,nativeScroll} : {}),
      viewport:{w:innerWidth,h:innerHeight,dpr:devicePixelRatio,
        scrollX,scrollY,scrollHeight:document.scrollingElement?.scrollHeight || 0},
      // Cached text pages add lines, not a second copy of observed nodes.
      // Keep the full walk in private history for target and delta checks.
      isContinuation:!!cached,scanChunk:!!resumed,sourceSnapshotRev,
      nodes:cached ? [] : walked.nodes, frames:cached ? [] : walked.frames,
      scrollRoots:cached ? [] : walked.scrollRoots,
      incomplete:walked.scanLimited || document.readyState==='loading' || document.readyState==='interactive',
      ...rendering,truncated:rendering.truncated || walked.scanLimited ||
        document.readyState==='loading' || document.readyState==='interactive',
      scanLimited:walked.scanLimited,scanExhausted:walked.scanExhausted,work:walked.work,
      pageChanged,contentSignal:walked.scanLimited ? null : contentSignal(walked.nodes,scopeKey),
      continuation:rendering.truncated || walked.scanLimited && !walked.scanExhausted ?
        {doc,rev,scope:scopeKey,offset:rendering.nextOffset} : null};
    if (old && Number(options.since) === old.rev) {
      const added = [], updated = [], removed = [];
      // Only actions need this comparison. Retaining a second JSON copy for
      // every ordinary read costs memory without adding any page evidence.
      const meaningfulBefore=options.actionChanges ? new Map(old.walked.nodes
        .filter(node=>node.actionable || node.scroll).map(node=>[node.ref,meaningfulNode(node)])) : null;
      for (const node of walked.nodes) {
        const before = old.nodes.get(node.ref);
        if (!before) added.push(node);
        else if (options.actionChanges ? meaningfulBefore.get(node.ref)!==meaningfulNode(node) : before!==current.get(node.ref)) updated.push(node);
      }
      const eligible=new Set(old.walked.nodes.filter(node=>!options.actionChanges || node.actionable || node.scroll).map(node=>node.ref));
      for (const ref of old.nodes.keys()) if (eligible.has(ref) && !current.has(ref)) removed.push(ref);
      if(options.actionChanges)result.changedRefs=[...added.map(node=>node.ref),...updated.map(node=>node.ref),...removed].slice(0,30);
      if (added.length + updated.length + removed.length <= 30) {
        result.delta = {baseRev:old.rev, added, updated, removed};
      }
    }
    return result;
  }
  function getImages() {
    if (!collectSecrets()) return [];
    const images = [], seen = new Set();
    const visit = root => {
      for (const el of root.querySelectorAll('img')) {
        const src = safeUrl(el.currentSrc || el.src);
        if (!/^https?:\/\//i.test(src) || src.length > 2048 || seen.has(src)) continue;
        seen.add(src);
        images.push({src: safeUrl(src), alt:clean(el.alt,200), width:el.naturalWidth || 0,
          height:el.naturalHeight || 0, visible:viewOf(el) === 'visible'});
        if (images.length >= 100) return;
      }
      for (const el of root.querySelectorAll('*')) {
        if (el.shadowRoot) visit(el.shadowRoot);
        if (el.localName === 'iframe') {
          try { if (frameDocument(el)) visit(frameDocument(el)); } catch (error) { /* foreign frame */ }
        }
        if (images.length >= 100) return;
      }
    };
    visit(document);
    return images;
  }
  function annotations(options = {}) {
    if (!collectSecrets()) return {doc,viewport:{w:innerWidth,h:innerHeight},boxes:[]};
    const nodes = walk(document.body, true, options.include_frames !== false).nodes;
    const screenRect = el => {
      const rect = rectOf(el);
      let x = rect.left, y = rect.top, w = rect.width, h = rect.height;
      let view = el.ownerDocument.defaultView;
      while (view && view !== window) {
        try {
          const frame = view.frameElement;
          if (!frame) return null;
          const outer = rectOf(frame);
          const sx = frame.offsetWidth ? outer.width/frame.offsetWidth : 1;
          const sy = frame.offsetHeight ? outer.height/frame.offsetHeight : 1;
          x = outer.left+((frame.clientLeft || 0)+x)*sx;
          y = outer.top+((frame.clientTop || 0)+y)*sy;
          w *= sx; h *= sy;
          view = view.parent;
        } catch (error) { return null; }
      }
      return {x,y,w,h};
    };
    return {doc, viewport:{w:innerWidth,h:innerHeight}, boxes:nodes
      .filter(node => node.actionable && node.view === 'visible' && !node.disabled && !node.sensitive)
      .slice(0,100).map(node => {
        const el = resolve(node.ref);
        const rect = el ? screenRect(el) : null;
        return rect ? {ref:node.ref,...rect} : null;
      }).filter(Boolean)};
  }
  function errors(options = {}) {
    const result = uncaught.slice();
    if (options.clear) uncaught.length = 0;
    return result;
  }
  function formValue(form, key) {
    if (!form) return null;
    // Named controls shadow instance properties, including the field collection.
    const getter = typeof HTMLFormElement === 'function' &&
      Object.getOwnPropertyDescriptor(HTMLFormElement.prototype,key)?.get;
    if (getter) return getter.call(form);
    if (key === 'elements') return Array.from(document.querySelectorAll('input,button,select,textarea,fieldset,object,output'))
      .filter(field => field.form === form);
    const attribute = typeof Element === 'function' ? Element.prototype.getAttribute : form.getAttribute;
    const value = attribute.call(form,key);
    if (key === 'action') return value ? new URL(value,document.baseURI).href : location.href;
    if (key === 'method') return /^(post|dialog)$/i.test(value || '') ? value.toLowerCase() : 'get';
    return value || 'application/x-www-form-urlencoded';
  }
  function effectOf(input = {}, formCache = null) {
    const el = input.ref ? resolve(input.ref) :
      input.action === 'press' ? document.activeElement : null;
    if (!el || el.nodeType!==1) return {effect:'unknown', risk:'none', code:'STALE_REF'};
    const action = input.action || 'click';
    const form = el.form || el.closest?.('form');
    const submit = action === 'press' && input.key === 'Enter' && !!form ||
      action === 'click' && (el.type === 'submit' || el.localName === 'form' ||
        el.localName === 'button' && (!el.type || el.type === 'submit'));
    const submitter = submit && el !== form && /^(submit|image)$/.test(el.type) ? el : null;
    const overrideMethod = submitter?.getAttribute('formmethod');
    const method = overrideMethod == null ? formValue(form,'method') || 'get' :
      /^(post|dialog)$/i.test(overrideMethod) ? overrideMethod.toLowerCase() : 'get';
    const name = nameOf(el).toLowerCase();
    const purchase = /\b(pay|buy|purchase|place order|checkout|order now|kaufen|bezahlen|acheter|payer|comprar|pagar|platiti|kupiti)\b/i.test(name);
    let analysis = form && formCache?.get(form);
    if (!analysis) {
      const fields = form ? Array.prototype.slice.call(formValue(form,'elements'),0,80).map(field => {
        const label = nameOf(field);
        const sensitive = sensitivity(field,label);
        return {name:clean(field.name,80), label, sensitive,
          value:sensitive ? '<redacted>' : clean(field.value,200)};
      }) : [];
      const payloadFields = [];
      let payloadError = false;
      if (form && !formCache) {
        try {
          // Snapshot fences need field identity, not payload. FormData fires
          // page formdata handlers; only explicit effect checks may build it.
          const data = submitter ? new FormData(form,submitter) : new FormData(form);
          for (const [name,value] of data.entries()) {
            // Previews stay bounded and redacted, but approval must bind every
            // successful control losslessly. Never authorize a partial payload.
            if (typeof value !== 'string' || name.length > 80 ||
                value.length > 32768 || payloadFields.length >= 80) {
              payloadFields.length = 0; payloadError = submit; break;
            }
            payloadFields.push([name,value]);
          }
        } catch (error) { payloadFields.length = 0; payloadError = true; }
      }
      analysis = {fields,payloadFields,payloadError};
      if (form && formCache) formCache.set(form,analysis);
    }
    const fields = analysis.fields;
    const payloadFields = analysis.payloadFields.slice();
    payloadFields.sort((a,b) => a[0] < b[0] ? -1 : a[0] > b[0] ? 1 :
      a[1] < b[1] ? -1 : a[1] > b[1] ? 1 : 0);
    const payment = purchase || fields.some(field => field.sensitive === 'payment');
    let host = '', actionUrl = '';
    try {
      const overrideAction = submitter?.getAttribute('formaction');
      const target = new URL(overrideAction == null ? formValue(form,'action') || location.href :
        overrideAction || location.href, document.baseURI || location.href);
      host = target.host; actionUrl = target.href;
    } catch (error) { /* invalid action */ }
    return {effect:submit ? method === 'get' ? 'navigate' : 'transmit' :
      action === 'click' && el.localName === 'a' ? 'navigate' :
      /^(fill|type|select)$/.test(action) ? 'input' :
      /^(check|click)$/.test(action) ? 'toggle' : 'unknown',
      ...(analysis.payloadError ? {code:'INVALID'} : {}),
      method, action_url_host:host, form_fields_preview:fields,
      action_url:actionUrl, enctype:formValue(form,'enctype') || '', payload_fields:payloadFields,
      risk:payment ? 'payment' : submit && method !== 'get' ? 'high' : 'none',
      name:nameOf(el), popup:el.closest?.('a')?.target === '_blank'};
  }
  const formSignatures = new WeakMap();
  function effectSignature(effect, includePayload = true) {
    const fields = effect.form_fields_preview;
    let formSignature = fields && formSignatures.get(fields);
    if (fields && !formSignature) {
      formSignature = JSON.stringify(fields.map(f=>[f.name,f.label,f.sensitive || null]));
      formSignatures.set(fields,formSignature);
    }
    // Snapshot retains the form preview once. The classified effect fence below
    // still compares the exact payload, including the native FormData submitter.
    return JSON.stringify([effect.effect,effect.risk,effect.method,effect.action_url,
      effect.enctype,effect.name]) + '|' + (formSignature || '') +
      (includePayload ? '|' + JSON.stringify(effect.payload_fields) : '');
  }
  function classifyEffect(input = {}) {
    const effect = effectOf(input);
    if (nativeBoundary) effect.payload_json = JSON.stringify(effect.payload_fields || []);
    return effect;
  }
  async function waitFor(input = {}) {
    const timeout = Math.max(1,Math.min(15000,Number(input.timeout_ms) || 5000));
    const started = performance.now();
    while (performance.now()-started < timeout) {
      const found = input.text ? document.body?.innerText?.includes(input.text) :
        input.ref ? !!resolve(input.ref) : input.gone_ref ? !resolve(input.gone_ref) :
        input.url_contains ? location.href.includes(input.url_contains) : false;
      if (found) return {ok:true,code:'OK',doc,rev,url:location.href};
      await new Promise(resolve => setTimeout(resolve,100));
    }
    return {ok:false,code:'TIMEOUT',doc,rev,url:location.href};
  }
  const readPages = new Map();
  let readRev=0;
  function readSnapshot(input,resume=null,refresh=false) {
    collectSecrets();
    const scope=input.scope_ref ? resolve(input.scope_ref) : document.body;
    if(!scope)return {error:'STALE_REF'};
    return {...walk(scope,false,input.include_frames!==false,resume,refresh),rev:++readRev};
  }
  function safeUrl(value) {
    try {
      const url = new URL(value,location.href);
      if (!/^https?:$/.test(url.protocol)) return '';
      url.username='';url.password='';url.hash='';
      for(const key of [...url.searchParams.keys()]) if(/^(token|code|key|sig|signature|auth|session|sessionid|access_token|id_token|refresh_token|password|pass|otp|api_key|apikey)$/i.test(key))url.searchParams.delete(key);
      return clean(url.href,2048);
    } catch (error) { return ''; }
  }
  const matchPages = new Map();
  function matchKey(kind,input) {
    return JSON.stringify([kind,input.scope_ref || '',input.include_frames !== false,
      input.text,input.mode || 'literal',!!input.case_sensitive,
      input.role,input.name,input.tag,input.selector,input.attributes || []]);
  }
  function resumeMatches(kind,input) {
    if(!input.continuation)return null;
    drainMutations();collectSecrets();
    const token=input.continuation,saved=matchPages.get(token.rev);
    if(token.kind!==kind || !saved || token.doc!==doc || token.scope!==(input.scope_ref || '') ||
        saved.key!==matchKey(kind,input) || saved.secrets!==secretSignature || token.offset!==saved.next)return {code:'STALE_CONTINUATION'};
    return saved;
  }
  function publishMatches(kind,input,saved,offset=0) {
    const limit=Math.max(1,Math.min(100,Math.trunc(Number(input.limit)||20)));
    const matches=[];let bytes=0;
    for(const match of saved.matches.slice(offset,offset+limit)) {
      const size=JSON.stringify(match).length;if(bytes+size>180000)break;
      matches.push(match);bytes+=size;
    }
    saved.next=offset+matches.length;
    const more=saved.next<saved.matches.length || saved.resume;
    return {code:'OK',doc,rev:saved.rev,matches,count:saved.matches.length,
      pageChanged:saved.epoch!==mutationEpoch,truncated:!!more,scanLimited:!!saved.resume,
      continuation:more ? {kind,doc,rev:saved.rev,scope:input.scope_ref || '',offset:saved.next} : null};
  }
  function retainMatches(kind,input,snap,matches,saved=null) {
    saved ||= {rev:snap.rev,key:matchKey(kind,input),epoch:mutationEpoch,secrets:secretSignature,matches:[],next:0,seen:new Set()};
    for(const match of matches)if(!saved.seen.has(match.ref)){saved.seen.add(match.ref);saved.matches.push(match);}
    saved.resume=snap.scanLimited && !snap.scanExhausted ? snap.resume : null;
    matchPages.set(saved.rev,saved);
    while(matchPages.size>5)matchPages.delete(matchPages.keys().next().value);
    return publishMatches(kind,input,saved,saved.next);
  }
  function textForNode(node,limit=20000) {
    const el=resolve(node.ref);
    if(!el)return '';
    if(el.nodeType===3 || node.role==='text')return clean(readRuns.get(el) || el.nodeValue || readableText(el),limit);
    if(!/^(paragraph|heading|listitem|cell|columnheader|button|link|checkbox|radio|switch|treeitem|gridcell|menuitem.*)$/.test(node.role) ||
      /^(listitem|cell|columnheader)$/.test(node.role) && Array.from(el.children).some(child=>!inlineChild(child)))return node.name;
    return clean(readableText(el),limit) || node.name;
  }
  function search(input = {}) {
    if (typeof input.text !== 'string' || !input.text || input.text.length > 128) return {code:'INVALID'};
    let regex = null;
    if (input.mode === 'regex') {
      // No quantifiers, groups, alternation or backrefs: page text cannot cause
      // the browser's regex engine to perform unbounded backtracking.
      if (/[?*+{}()|]|\\[1-9]/.test(input.text)) return {code:'INVALID',reason:'UNSAFE_REGEX'};
      try { regex = new RegExp(input.text,input.case_sensitive ? '' : 'i'); }
      catch (error) { return {code:'INVALID',reason:'INVALID_REGEX'}; }
    } else if (input.mode && input.mode !== 'literal') return {code:'INVALID'};
    const resumed=resumeMatches('search',input);
    if(resumed?.code)return resumed;
    if(resumed && resumed.next<resumed.matches.length)return publishMatches('search',input,resumed,resumed.next);
    const snap = readSnapshot(input,resumed?.resume,resumed?.epoch!==mutationEpoch);
    if (snap.error) return {code:snap.error};
    const matches = [];
    const needle = input.case_sensitive ? input.text : input.text.toLowerCase();
    for (const node of snap.nodes) {
      if (node.sensitive || node.view==='hidden' || node.view==='offscreen' && node.offscreenReason!=='viewport' || node.hit==='covered') continue;
      const text=[textForNode(node),node.description].filter(Boolean).join(' ');
      if(!text)continue;
      const found = regex ? regex.test(text) : (input.case_sensitive ? text : text.toLowerCase()).includes(needle);
      if (found) {
        matches.push({ref:node.ref,role:node.role,text:clean(text,500)});
      }
    }
    return retainMatches('search',input,snap,matches,resumed);
  }
  function query(input = {}) {
    const allowed = ['href','src','alt','title','type','placeholder','role','aria-label','aria-controls','aria-expanded','aria-selected','aria-checked','aria-pressed','aria-required','aria-readonly','aria-invalid','min','max','step'];
    const attributes = input.attributes || [];
    if (!Array.isArray(attributes) || attributes.length > 20 || attributes.some(key => !allowed.includes(key))) return {code:'INVALID'};
    for (const key of ['role','name','tag','selector']) if (input[key] !== undefined && (typeof input[key] !== 'string' || input[key].length > 200)) return {code:'INVALID'};
    if (input.selector && !/^(?:[a-z][a-z0-9-]*|[.#][a-zA-Z_][a-zA-Z0-9_-]*|\[role="[a-z-]+"\])$/.test(input.selector)) return {code:'INVALID'};
    const resumed=resumeMatches('query',input);
    if(resumed?.code)return resumed;
    if(resumed && resumed.next<resumed.matches.length)return publishMatches('query',input,resumed,resumed.next);
    const snap = readSnapshot(input,resumed?.resume,resumed?.epoch!==mutationEpoch);
    if (snap.error) return {code:snap.error};
    const matches = [];
    for (const node of snap.nodes) {
      const el = resolve(node.ref);
      if (!el || el.nodeType!==1 || node.view==='hidden' || node.view==='offscreen' && node.offscreenReason!=='viewport' || node.hit==='covered' || node.sensitive) continue;
      if (input.role && node.role !== input.role || input.name && node.name !== input.name || input.tag && el.localName !== input.tag || input.selector && !el.matches(input.selector)) continue;
      const values = {};
      for (const key of attributes) {
        const value = el.getAttribute(key);
        if (value !== null) values[key] = key === 'href' || key === 'src' ? safeUrl(value) : clean(value,300);
      }
      matches.push({ref:node.ref,role:node.role,name:node.name,attributes:values,
        ...(el.localName==='select' ? {options:Array.from(el.options).slice(0,20).map(option=>({label:clean(option.label),selected:!!option.selected,disabled:!!option.disabled})),optionsCount:el.options.length} : {})});
    }
    return retainMatches('query',input,snap,matches,resumed);
  }
  function extract(input = {}) {
    drainMutations();collectSecrets();
    const max=Math.max(200,Math.min(100000,Number(input.max_chars)||20000)),scope=input.scope_ref || '';
    let saved,offset=0;
    if(input.continuation) {
      const token=input.continuation;saved=readPages.get(token.rev);
      if(token.kind!=='extract' || !saved || token.doc!==doc || token.scope!==scope ||
          saved.secrets!==secretSignature || saved.key!==matchKey('extract',input) || token.offset!==saved.next)return {code:'STALE_CONTINUATION'};
      offset=token.offset;
    }
    if(!saved || offset>=saved.blocks.length && saved.resume) {
      const snap=readSnapshot(input,saved?.resume,saved?.epoch!==mutationEpoch);if(snap.error)return {code:snap.error};
      saved ||= {rev:snap.rev,key:matchKey('extract',input),blocks:[],secrets:secretSignature,epoch:mutationEpoch,next:0,
        tables:new Set(),rows:new Set(),seen:new Set(),headings:[]};
      for(const node of snap.nodes) {
        if(saved.seen.has(node.ref))continue;saved.seen.add(node.ref);
        if(node.sensitive || node.view==='hidden' || node.view==='offscreen' && node.offscreenReason!=='viewport' || node.hit==='covered')continue;
        const el=resolve(node.ref);if(!el)continue;
        if(!/^(text|paragraph|heading|listitem|cell|columnheader|link|img|row|table)$/.test(node.role))continue;
        if(node.role==='table') {
          if(!saved.tables.has(el)) {
            saved.tables.add(el);
            const columns=Array.from(el.querySelectorAll('th')).slice(0,30).map(cell=>clean(readableText(cell)));
            saved.blocks.push({kind:'table',ref:node.ref,text:columns.join(' | '),columns});
          }
          continue;
        }
        // Ordinary data tables use one block per row. Layout tables with
        // nested structure retain the normal ordered text walk instead.
        const row=el.nodeType===1 ? el.closest('tr') : el.parentElement?.closest('tr');
        if(row && Array.from(row.cells).every(cell=>!cell.querySelector('table,ul,ol,p,button,a,input,select,textarea'))) {
          if(saved.rows.has(row))continue;saved.rows.add(row);
          const text=Array.from(row.cells).map(cell=>clean(readableText(cell),2000)).join(' | ');
          saved.blocks.push({kind:'row',ref:refOf(row),text,row:refOf(row)});continue;
        }
        if(node.role==='row')continue;
        let text=textForNode(node);
        if(!text && !/^(link|img)$/.test(node.role))continue;
        if(node.role==='heading') {
          saved.headings.length=node.level-1;saved.headings[node.level-1]=node.name;
          text=Array(node.level+1).join('#')+' '+text;
        }
        if(node.role==='link')text=`[${node.name}](${safeUrl(el.href)})`;
        if(node.role==='img')text=`![${node.name}](${safeUrl(el.currentSrc || el.src || '')})`;
        if(node.role==='listitem')text='- '+text;
        for(let start=0;start<text.length;start+=180) saved.blocks.push({kind:node.role,ref:node.ref,
          text:text.slice(start,start+180),part:Math.floor(start/180),more:start+180<text.length,
          ...(node.role==='heading' && start===0 ? {headings:saved.headings.filter(Boolean)} : {}),clipped:text.endsWith('…')});
      }
      saved.scanLimited=snap.scanLimited;
      saved.resume=snap.scanLimited && !snap.scanExhausted ? snap.resume : null;
      readPages.set(saved.rev,saved);while(readPages.size>5)readPages.delete(readPages.keys().next().value);
    }
    const blocks=[],lines=[];let size=0,bytes=0,next=offset;
    for(;next<saved.blocks.length && blocks.length<1000;next++) {
      const block=saved.blocks[next],encoded=JSON.stringify(block).length;
      if(size+block.text.length+1>max || bytes+encoded+block.text.length>180000)break;
      blocks.push(block);lines.push(block.text);size+=block.text.length+1;bytes+=encoded+block.text.length;
    }
    if(next===offset && next<saved.blocks.length) {
      const block=saved.blocks[next++];blocks.push({...block,text:clean(block.text,max),clipped:true});lines.push(clean(block.text,max));
    }
    saved.next=next;
    const more=next<saved.blocks.length || saved.resume;
    return {code:'OK',doc,rev:saved.rev,text:lines.join('\n')+(more ? '\n(continued)' : ''),blocks,
      context:saved.headings.filter(Boolean),url:safeUrl(location.href),pageChanged:saved.epoch!==mutationEpoch,
      incomplete:saved.scanLimited || document.readyState==='loading' || document.readyState==='interactive',
      truncated:!!more || saved.scanLimited,scanLimited:!!saved.scanLimited,
      continuation:more ? {kind:'extract',doc,rev:saved.rev,scope,offset:next} : null};
  }
  function sanitizeObservationText(texts) {
    if (!Array.isArray(texts) || texts.length>3000 ||
        texts.some(text=>typeof text !== 'string' || text.length>2048) ||
        texts.reduce((size,text)=>size+text.length,0)>200000)
      return {code:'INVALID',reason:'observation_text_limit'};
    if(!collectSecrets())return {code:'INVALID',reason:'privacy_scan_limit'};
    // CDP owners sanitize batches in this private world without learning values.
    return {code:'OK',texts:texts.map(text=>clean(text,200))};
  }
  var dispatchBrowserAction;
  // __UBC_ACTION_MODULE__
  const bridge = Object.freeze({version:2, snapshot, getImages, annotations, errors,
    act:input => actionsReadOnly ? result('NEEDS_USER',rev,'browser_page_bridge_unavailable') :
      typeof dispatchBrowserAction === 'function' ? dispatchBrowserAction(input) : act(input), classifyEffect, waitFor, extract, search, query, waitStable,
    prepareInput,recheckInput,inputTarget,inputCaret,finishInput,coordinateRef,
    documentIdentity:()=>({doc,rev}),
    // CDP callers request an object handle in this same private world, then
    // describe its backend identity. This helper cannot grant action authority.
    observationTarget:input => input?.doc === doc && resolve(input.ref) && !sensitivity(resolve(input.ref),nameOf(resolve(input.ref))) ? resolve(input.ref) : null,
    sanitizeObservationText,
    sanitizeCdp:input=>sanitizeObservationText(input.texts),
    nativeCancel:sequence => {
      if (nativeBoundary) cancelledThrough = Math.max(cancelledThrough,sequence);
    },
    nativeRetire:() => {
      if (nativeBoundary) nativeStopped = true;
      observer.disconnect();
      for (const [root,watcher] of observedRoots) releaseRoot(root,watcher);
      observedRoots.clear(); history.clear(); readPages.clear(); matchPages.clear(); previous = null;
    }});
  Object.defineProperty(window,bridgeKey,{value:bridge,writable:false,configurable:false,enumerable:false});
  return true;
})();
''';

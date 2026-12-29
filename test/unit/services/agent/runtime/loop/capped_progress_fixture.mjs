// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { webcrypto } from 'node:crypto';
import vm from 'node:vm';

// A layout-backed DOM with 3,500 text rows. Run the shipped reader, including
// its real cap and text rendering. No browser install or network is needed.
const actions = readFileSync('lib/services/agent/browser/browser_page_action_script.dart', 'utf8')
  .split("const browserPageActionSource = r'''\n")[1].split("\n''';")[0];
const source = readFileSync('lib/services/agent/browser/browser_page_agent_script.dart', 'utf8')
  .split("const browserPageAgentSource = r'''\n")[1].split("\n''';")[0]
  .replace('// __UBC_ACTION_MODULE__', actions)
  .replace('__UBC_AGENT_KEY__', '"agent"');
const document = { getElementById: () => null, title: 'Long catalog' };
const window = { innerWidth: 400, innerHeight: 900, addEventListener() {} };
document.defaultView = window;
const matches = (node, selector) => selector.split(',').some(part => {
  const match = /^([\w-]+|\*)?(?:\[([\w-]+)\])?$/.exec(part.trim());
  return match && (!match[1] || match[1] === '*' || node.localName === match[1]) &&
    (!match[2] || node.hasAttribute(match[2]));
});
class Element {
  constructor(tag, text = '', index = 0) {
    Object.assign(this, {localName:tag, children:[], parentElement:null,
      ownerDocument:document, nodeType:1, isConnected:true, tabIndex:-1,
      attrs:{}, index, scrollTop:0, scrollLeft:0, clientHeight:900,
      scrollHeight:900, clientWidth:400, scrollWidth:400});
    this.childNodes = text ? [{nodeType:3, nodeValue:text, parentElement:this,
      ownerDocument:document, isConnected:true}] : this.children;
  }
  getAttribute(name) { return this.attrs[name] ?? null; }
  hasAttribute(name) { return name in this.attrs; }
  getRootNode() { return document; }
  closest() { return null; }
  querySelectorAll(selector) {
    return this.children.flatMap(child => [
      ...(matches(child, selector) ? [child] : []), ...child.querySelectorAll(selector),
    ]);
  }
  querySelector(selector) { return this.querySelectorAll(selector)[0] ?? null; }
  getBoundingClientRect() {
    const top = this.localName === 'body' ? 0 : this.index * 24;
    const height = this.localName === 'body' ? 900 : 24;
    return {left:0, top, right:400, bottom:top+height, width:400, height};
  }
  contains(node) {
    for (; node; node = node.parentElement) if (node === this) return true;
    return false;
  }
  scrollIntoView() {}
  focus() { document.activeElement = this; }
  dispatchEvent(event) {
    if (event.type === 'click') this.onclick?.();
    return true;
  }
}
const body = new Element('body');
const more = new Element('button', 'Load more');
function appendRows(count) {
  for (let i = 0; i < count; i++) {
    const index = body.children.length;
    const row = new Element('p', `Result ${index}`, index);
    row.parentElement = body;
    body.children.push(row);
  }
  body.scrollHeight = body.children.length * 24;
}
more.parentElement = body;
body.children.push(more);
appendRows(3500);
more.onclick = () => appendRows(10);
document.body = document.documentElement = document.scrollingElement = body;
document.querySelectorAll = selector => body.querySelectorAll(selector);
document.elementFromPoint = (_, y) => body.children[Math.floor(y / 24)] ?? body;
document.activeElement = null;
let clock = 0;
class Event {
  constructor(type, options) { this.type = type; Object.assign(this, options); }
}
const context = vm.createContext({window, document, crypto:webcrypto, URL, WeakRef,
  location:{href:'https://example.com/catalog'},
  btoa:value => Buffer.from(value, 'binary').toString('base64'),
  performance:{now:() => clock}, MutationObserver:class { observe() {} },
  requestAnimationFrame:callback => { clock += 16; callback(); },
  setTimeout:(callback, delay = 0) => setTimeout(() => { clock += delay; callback(); }, 0),
  clearTimeout, PointerEvent:Event, MouseEvent:Event,
  innerWidth:400, innerHeight:900, devicePixelRatio:1,
  scrollX:0, scrollY:0,
  getComputedStyle:() => ({display:'block', visibility:'visible', opacity:'1',
    cursor:'auto', overflowY:'visible', overflowX:'visible'}),
});
vm.runInContext(source, context);
const trace = [];
for (let i = 0; i <= 12; i++) {
  const snapshot = window.agent.snapshot({max_chars:2000});
  assert.equal(snapshot.nodes.length, 3000);
  assert.equal(snapshot.scanLimited, true);
  assert.equal(snapshot.contentSignal, null);
  assert.ok(!snapshot.nodes.some(node => node.name === 'Result 3500'));
  trace.push(snapshot);
  if (i < 12) {
    const button = snapshot.nodes.find(node => node.name === 'Load more');
    const outcome = await window.agent.act({doc:snapshot.doc, ref:button.ref, action:'click'});
    assert.equal(outcome.code, 'OK');
    assert.equal(body.children.length, 3501 + (i + 1) * 10);
  }
}
process.stdout.write(JSON.stringify(trace));

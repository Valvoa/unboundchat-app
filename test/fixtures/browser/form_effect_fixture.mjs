// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

// Run the shipped classifier in a small DOM model, like the Android fixture.
// Named controls override own properties; prototype getters keep native values.
const script = readFileSync('lib/services/agent/browser/browser_page_agent_script.dart', 'utf8');
const start = script.indexOf('  function formValue(');
const classifier = script.slice(start < 0 ? script.indexOf('  function effectOf(') : start,
  script.indexOf('  const formSignatures ='));
const attrs = value => Object.fromEntries([...value.matchAll(/([\w-]+)="([^"]*)"/g)]
  .map(([, key, value]) => [key, value]));
class Element {
  constructor(tag, attributes = {}) {
    this.localName = tag; this.attrs = attributes; this.nodeType = 1;
    this.name = attributes.name || ''; this.value = attributes.value || '';
    this.type = attributes.type || (tag === 'button' ? 'submit' : 'text');
  }
  getAttribute(name) { return this.attrs[name] ?? null; }
  closest(tag) { return tag === 'form' ? this.form : null; }
  querySelectorAll() { return this.controls || []; }
}
const pageUrl = 'https://example.org/dir/page?old=1';
const baseUrl = 'https://example.org/base/';
class HTMLFormElement extends Element {
  get action() { return this.attrs.action ? new URL(this.attrs.action, baseUrl).href : pageUrl; }
  get method() { return (this.attrs.method || 'get').toLowerCase(); }
  get elements() { return this.controls; }
  get enctype() { return this.attrs.enctype || 'application/x-www-form-urlencoded'; }
}
function fixture(html, fallback = false) {
  const form = new HTMLFormElement('form', attrs(/<form([^>]*)>/.exec(html)[1]));
  form.controls = [...html.matchAll(/<(input|button)\b([^>]*)>/g)].map(([, tag, raw]) => {
    const field = new Element(tag, attrs(raw)); field.form = form; return field;
  });
  for (const control of form.controls) {
    if (control.name) Object.defineProperty(form, control.name, { value: control });
  }
  const button = form.controls.find(field => field.localName === 'button');
  const context = vm.createContext({
    Element, HTMLFormElement: fallback ? class {} : HTMLFormElement,
    document: { baseURI: baseUrl, activeElement: button, querySelectorAll: () => form.controls }, location: { href: pageUrl }, URL,
    resolve: () => button, clean: value => String(value || ''),
    nameOf: field => field.attrs['aria-label'] || field.name || 'Continue',
    sensitivity: field => field.type === 'password' ? 'password' : null,
    FormData: class {
      constructor(form, submitter) { this.form = form; this.submitter = submitter; }
      *entries() {
        for (const field of this.form.controls) {
          if (field.name && (field.localName !== 'button' || field === this.submitter)) yield [field.name, field.value];
        }
      }
    },
  });
  vm.runInContext(classifier, context);
  return { form, context, effect: action => vm.runInContext(`effectOf({ref:'e1',action:'${action}',key:'Enter'})`, context) };
}
const cases = [
  ['named action GET', '<form action="search" method="get"><input name="action"><button name="go" value="yes"></button></form>', `${baseUrl}search`, 'get'],
  ['named method POST', '<form action="/send" method="post"><input name="method"><button></button></form>', 'https://example.org/send', 'post'],
  ['relative action', '<form action="../search" method="post"><button></button></form>', 'https://example.org/search', 'post'],
  ['missing action', '<form method="get"><input name="action"><button></button></form>', pageUrl, 'get'],
  ['empty action', '<form action="" method="post"><button></button></form>', pageUrl, 'post'],
  ['cross-origin button POST', '<form action="/search" method="get"><button formaction="https://other.example/send" formmethod="post" name="go" value="yes"></button></form>', 'https://other.example/send', 'post'],
  ['button GET', '<form action="/send" method="post"><button formaction="find" formmethod="get"></button></form>', `${baseUrl}find`, 'get'],
  ['empty button action', '<form action="/send" method="post"><button formaction=""></button></form>', pageUrl, 'post'],
  ['named collection and encoding', '<form action="/send" method="post"><input name="elements"><input name="enctype"><input type="password" name="secret" value="fixture-private"><button></button></form>', 'https://example.org/send', 'post'],
];
let failures = 0;
for (const fallback of [false, true]) for (const action of ['click', 'press']) for (const [name, html, url, method] of cases) {
  try {
    const { form, effect } = fixture(html, fallback);
    if (name.includes('named action')) assert.equal(form.action.localName, 'input');
    const result = effect(action);
    assert.equal(result.action_url, url, `${name}: action URL`);
    assert.equal(result.action_url_host, new URL(url).host, `${name}: host`);
    assert.equal(result.method, method, `${name}: method`);
    assert.equal(result.effect, method === 'get' ? 'navigate' : 'transmit');
    assert.equal(result.risk, method === 'get' ? 'none' : 'high');
    assert.equal(result.code, undefined);
    assert.equal(result.enctype, 'application/x-www-form-urlencoded');
    if (name === 'named collection and encoding') {
      assert.equal(result.form_fields_preview.find(field => field.name === 'secret').value, '<redacted>');
      assert.equal(result.form_fields_preview.find(field => field.name === 'secret').sensitive, 'password');
    }
    if (html.includes('name="go"')) assert.ok(result.payload_fields.some(([key, value]) => key === 'go' && value === 'yes'));
  } catch (error) {
    failures++; console.error(`${fallback ? 'fallback' : 'native'} ${name}: ${error.message}`);
  }
}
assert.equal(failures, 0, 'form classification failures');
console.log('Form effects: 36 checks passed');

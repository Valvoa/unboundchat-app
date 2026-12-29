// PDF.js text/data host only. No DOM, canvas, Worker, fetch, or WASM exports.
// Original PDF worker's LoopbackPort stays in this same guest job queue.
import './guest_streams.js';

class GuestURLSearchParams {
  #values;
  constructor(search = '') {
    this.#values = String(search).replace(/^\?/, '').split('&').filter(Boolean).map(part => {
      const split = part.indexOf('='), decode = s => decodeURIComponent(s.replace(/\+/g, ' '));
      return split < 0 ? [decode(part), ''] : [decode(part.slice(0, split)), decode(part.slice(split + 1))];
    });
  }
  get size() {return this.#values.length;}
  get(name) {return this.#values.find(pair => pair[0] === String(name))?.[1] ?? null;}
  getAll(name) {return this.#values.filter(pair => pair[0] === String(name)).map(pair => pair[1]);}
  has(name) {return this.#values.some(pair => pair[0] === String(name));}
  *keys() {for (const [key] of this.#values) yield key;}
  *values() {for (const [, value] of this.#values) yield value;}
  *entries() {yield* this.#values;}
  [Symbol.iterator]() {return this.entries();}
  toString() {return this.#values.map(([k, v]) => encodeURIComponent(k) + '=' + encodeURIComponent(v)).join('&');}
}
class GuestURL {
  constructor(input, base) {
    input = String(input).trim();
    if (/[\x00-\x20\x7f]/.test(input)) throw new TypeError('Invalid URL');
    if (!/^[A-Za-z][A-Za-z0-9+.-]*:/.test(input)) {
      if (base === undefined) throw new TypeError('Relative URL requires base');
      const origin = new GuestURL(base);
      if (!origin.host) throw new TypeError('Opaque relative URL');
      input = input.startsWith('//') ? origin.protocol + input : origin.origin +
        (input.startsWith('/') ? input : origin.pathname.slice(0, origin.pathname.lastIndexOf('/') + 1) + input);
    }
    const match = /^([A-Za-z][A-Za-z0-9+.-]*:)(?:\/\/([^/?#]*))?([^?#]*)(\?[^#]*)?(#.*)?$/.exec(input);
    if (!match) throw new TypeError('Invalid URL');
    this.protocol = match[1].toLowerCase(); this.host = (match[2] ?? '').toLowerCase();
    this.username = ''; this.password = '';
    if (this.host.includes('@')) {
      const split = this.host.lastIndexOf('@'), credentials = this.host.slice(0, split).split(':');
      this.username = credentials[0]; this.password = credentials.slice(1).join(':'); this.host = this.host.slice(split + 1);
    }
    if (['http:', 'https:', 'ftp:'].includes(this.protocol) && !this.host) throw new TypeError('URL requires host');
    this.hostname = this.host.replace(/:\d+$/, ''); this.port = /:(\d+)$/.exec(this.host)?.[1] ?? '';
    if ((this.protocol === 'http:' && this.port === '80') || (this.protocol === 'https:' && this.port === '443')) {
      this.host = this.hostname; this.port = '';
    }
    this.pathname = match[3] || (this.host ? '/' : '');
    if (this.host) {
      const parts = [];
      for (const part of this.pathname.split('/')) {
        if (part === '.' || /^%2e$/i.test(part)) continue;
        if (part === '..' || /^(?:\.%2e|%2e\.|%2e%2e)$/i.test(part)) {parts.pop(); continue;}
        parts.push(part);
      }
      this.pathname = parts.join('/') || '/';
    }
    this.search = match[4] ?? ''; this.hash = match[5] ?? '';
    this.searchParams = new GuestURLSearchParams(this.search);
    this.origin = ['http:', 'https:', 'ftp:'].includes(this.protocol) ? this.protocol + '//' + this.host : 'null';
    this.href = this.protocol + (match[2] === undefined ? '' : '//' +
      (this.username ? this.username + (this.password ? ':' + this.password : '') + '@' : '') + this.host) +
      this.pathname + this.search + this.hash;
  }
  toString() {return this.href;}
  toJSON() {return this.href;}
  static parse(input, base) {try {return new GuestURL(input, base);} catch {return null;}}
  static canParse(input, base) {return GuestURL.parse(input, base) !== null;}
  static createObjectURL() {throw new TypeError('Guest object URLs unavailable');}
  static revokeObjectURL() {}
}

// Numeric transform values only; this is not a DOM object or rendering context.
class GuestDOMMatrix {
  constructor(values = [1, 0, 0, 1, 0, 0]) {
    if (!Array.isArray(values) && !ArrayBuffer.isView(values)) throw new TypeError('Matrix requires numeric values');
    if (values.length !== 6 || ![...values].every(Number.isFinite)) throw new TypeError('Only finite 2D matrices supported');
    [this.a, this.b, this.c, this.d, this.e, this.f] = values;
  }
  get is2D() {return true;}
  get m11() {return this.a;} get m12() {return this.b;} get m21() {return this.c;} get m22() {return this.d;}
  get m41() {return this.e;} get m42() {return this.f;}
  multiplySelf(other) {
    const {a,b,c,d,e,f} = this;
    this.a = a * other.a + c * other.b; this.b = b * other.a + d * other.b;
    this.c = a * other.c + c * other.d; this.d = b * other.c + d * other.d;
    this.e = a * other.e + c * other.f + e; this.f = b * other.e + d * other.f + f; return this;
  }
  multiply(other) {return new GuestDOMMatrix([this.a,this.b,this.c,this.d,this.e,this.f]).multiplySelf(other);}
  translateSelf(x = 0, y = 0) {return this.multiplySelf(new GuestDOMMatrix([1,0,0,1,x,y]));}
  scaleSelf(x = 1, y = x) {return this.multiplySelf(new GuestDOMMatrix([x,0,0,y,0,0]));}
  invertSelf() {
    const {a,b,c,d,e,f} = this, determinant = a*d-b*c;
    [this.a,this.b,this.c,this.d,this.e,this.f] = determinant === 0 ? Array(6).fill(NaN) :
      [d/determinant,-b/determinant,-c/determinant,a/determinant,(c*f-d*e)/determinant,(b*e-a*f)/determinant];
    return this;
  }
  inverse() {return new GuestDOMMatrix([this.a,this.b,this.c,this.d,this.e,this.f]).invertSelf();}
  transformPoint({x = 0, y = 0} = {}) {return {x:this.a*x+this.c*y+this.e, y:this.b*x+this.d*y+this.f, z:0, w:1};}
}
for (const [name, value] of Object.entries({URL: GuestURL, URLSearchParams: GuestURLSearchParams,
  DOMMatrix: GuestDOMMatrix, navigator: Object.freeze({platform: '', userAgent: 'UnboundChat guest'})})) {
  Object.defineProperty(globalThis, name, {value, writable: false, configurable: false});
}
if (typeof Promise.try !== 'function') Promise.try = (callback, ...args) => new Promise(resolve => resolve(callback(...args)));

class NoCanvas {
  create() {throw new Error('Guest canvas rendering unavailable');}
  reset() {throw new Error('Guest canvas rendering unavailable');}
  destroy() {}
}
class NoFilters {destroy() {}}
class NoExternalBinary {
  fetch() {return Promise.reject(new Error('External PDF resources unavailable'));}
}

export function pdfNamespace(original, WorkerMessageHandler) {
  Object.defineProperty(globalThis, 'pdfjsWorker', {value: Object.freeze({WorkerMessageHandler}), writable: false, configurable: false});
  return Object.freeze({...original, getDocument(src = {}) {
    if (typeof src === 'string' || src instanceof URL) throw new Error('PDF network source unavailable');
    const source = src instanceof ArrayBuffer || ArrayBuffer.isView(src) ? {data: src} : src;
    if (!source || !source.data || source.url || source.range || source.enableXfa) throw new Error('PDF requires local binary data');
    // Text and metadata capability: no native/browser object is supplied.
    return original.getDocument({...source, CanvasFactory: NoCanvas, FilterFactory: NoFilters,
      BinaryDataFactory: NoExternalBinary, disableFontFace: true,
      isOffscreenCanvasSupported: false, isImageDecoderSupported: false,
      useWorkerFetch: false, useWasm: false, useSystemFonts: false});
  }});
}

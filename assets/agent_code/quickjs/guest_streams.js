// Pure guest data/event shims. All callbacks/jobs remain in ONE QuickJS runtime.
// The C helpers are captured during trusted bootstrap and removed before code.
const now = globalThis.__ub_clock;
const updateTimers = globalThis.__ub_timer_count;
const detachBuffers = globalThis.__ub_detach;
delete globalThis.__ub_clock;
delete globalThis.__ub_timer_count;
delete globalThis.__ub_detach;
const pendingTimers = Array(128).fill(null);
let pendingTimerCount = 0;
let nextTimer = 0;
const install = (name, value) => Object.defineProperty(globalThis, name, {value, writable: false, configurable: false});
const bytesOf = value => value === undefined ? new Uint8Array() :
  value instanceof ArrayBuffer ? new Uint8Array(value) : ArrayBuffer.isView(value)
    ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength) : (() => {throw new TypeError('Expected BufferSource');})();

export class GuestTextEncoder {
  get encoding() { return 'utf-8'; }
  encode(input = '') {
    input = String(input);
    // At most three UTF8 bytes per UTF16 code unit; avoid a JS-value array for
    // the shipped 5MB console bound and 20MB input/output byte capabilities.
    const bytes = new Uint8Array(input.length * 3); let used = 0;
    for (const char of input) {
      let c = char.codePointAt(0);
      if (c >= 0xd800 && c <= 0xdfff) c = 0xfffd;
      if (c < 128) bytes[used++] = c;
      else if (c < 2048) {bytes[used++] = 0xc0 | (c >> 6); bytes[used++] = 0x80 | (c & 63);}
      else if (c < 65536) {bytes[used++] = 0xe0 | (c >> 12); bytes[used++] = 0x80 | ((c >> 6) & 63); bytes[used++] = 0x80 | (c & 63);}
      else {bytes[used++] = 0xf0 | (c >> 18); bytes[used++] = 0x80 | ((c >> 12) & 63); bytes[used++] = 0x80 | ((c >> 6) & 63); bytes[used++] = 0x80 | (c & 63);}
    }
    return bytes.slice(0, used);
  }
  encodeInto(input, destination) {
    if (!(destination instanceof Uint8Array)) throw new TypeError('Expected Uint8Array');
    let read = 0, written = 0;
    for (const char of String(input)) {
      const bytes = this.encode(char);
      if (written + bytes.length > destination.length) break;
      destination.set(bytes, written); written += bytes.length; read += char.length;
    }
    return {read, written};
  }
}

const windows1252 = [0x20ac,0x81,0x201a,0x192,0x201e,0x2026,0x2020,0x2021,0x2c6,0x2030,0x160,0x2039,0x152,0x8d,0x17d,0x8f,
  0x90,0x2018,0x2019,0x201c,0x201d,0x2022,0x2013,0x2014,0x2dc,0x2122,0x161,0x203a,0x153,0x9d,0x17e,0x178];
export class GuestTextDecoder {
  #pending = new Uint8Array(); #bom = false;
  constructor(label = 'utf-8', {fatal = false, ignoreBOM = false} = {}) {
    label = String(label).trim().toLowerCase();
    this.encoding = ['utf-8','utf8','unicode-1-1-utf-8'].includes(label) ? 'utf-8' :
      ['utf-16','utf-16le'].includes(label) ? 'utf-16le' : label === 'utf-16be' ? label :
      ['windows-1252','latin1','iso-8859-1','ascii','us-ascii'].includes(label) ? 'windows-1252' : null;
    if (!this.encoding) throw new RangeError('Unsupported encoding');
    this.fatal = Boolean(fatal); this.ignoreBOM = Boolean(ignoreBOM);
  }
  decode(input, {stream = false} = {}) {
    const incoming = bytesOf(input), bytes = new Uint8Array(this.#pending.length + incoming.length);
    bytes.set(this.#pending); bytes.set(incoming, this.#pending.length); this.#pending = new Uint8Array();
    let text = '', i = 0;
    const error = () => {
      if (this.fatal) {this.#pending = new Uint8Array(); this.#bom = false; throw new TypeError('Invalid encoded input');}
      return '\ufffd';
    };
    while (i < bytes.length) {
      if (this.encoding === 'windows-1252') {
        const c = bytes[i++]; text += String.fromCodePoint(c >= 128 && c < 160 ? windows1252[c - 128] : c); continue;
      }
      if (this.encoding.startsWith('utf-16')) {
        const start = i;
        if (i + 1 === bytes.length) {if (stream) {this.#pending = bytes.slice(i); break;} text += error(); break;}
        const unit = j => this.encoding === 'utf-16le' ? bytes[j] | bytes[j + 1] << 8 : bytes[j] << 8 | bytes[j + 1];
        const c = unit(i); i += 2;
        if (c >= 0xd800 && c <= 0xdbff) {
          if (i + 1 >= bytes.length) {if (stream) {this.#pending = bytes.slice(start); break;} text += error(); continue;}
          const d = unit(i);
          if (d < 0xdc00 || d > 0xdfff) {text += error(); continue;}
          i += 2; text += String.fromCodePoint(0x10000 + ((c - 0xd800) << 10) + d - 0xdc00);
        } else text += c >= 0xdc00 && c <= 0xdfff ? error() : String.fromCharCode(c);
        continue;
      }
      const start = i, c = bytes[i++];
      if (c < 128) {text += String.fromCharCode(c); continue;}
      let remaining, value, lower = 128, upper = 191;
      if (c >= 0xc2 && c <= 0xdf) {remaining = 1; value = c & 31;}
      else if (c >= 0xe0 && c <= 0xef) {remaining = 2; value = c & 15; if (c === 0xe0) lower = 160; if (c === 0xed) upper = 159;}
      else if (c >= 0xf0 && c <= 0xf4) {remaining = 3; value = c & 7; if (c === 0xf0) lower = 144; if (c === 0xf4) upper = 143;}
      else {text += error(); continue;}
      let valid = true;
      for (let n = 0; n < remaining; n++) {
        if (i === bytes.length) {
          if (stream) {this.#pending = bytes.slice(start); i = bytes.length; valid = false;}
          else {text += error(); valid = false;}
          break;
        }
        const d = bytes[i];
        if (d < lower || d > upper) {text += error(); valid = false; break;}
        i++; value = value << 6 | d & 63; lower = 128; upper = 191;
      }
      if (valid) text += String.fromCodePoint(value);
    }
    if (!this.#bom && text.length) {
      this.#bom = true;
      if (!this.ignoreBOM && text.charCodeAt(0) === 0xfeff && this.encoding !== 'windows-1252') text = text.slice(1);
    }
    if (!stream) {this.#pending = new Uint8Array(); this.#bom = false;}
    return text;
  }
}
install('TextEncoder', GuestTextEncoder); install('TextDecoder', GuestTextDecoder);
const b64decode = Uint8Array.fromBase64.bind(Uint8Array), b64encode = Uint8Array.prototype.toBase64;
const invalidCharacter = () => {const error = new Error('Invalid character'); error.name = 'InvalidCharacterError'; return error;};
install('atob', input => {
  let text = String(input).replace(/[\t\n\f\r ]/g, '');
  if (text.length % 4 === 0) text = text.replace(/={1,2}$/, '');
  if (text.length % 4 === 1 || /[^A-Za-z0-9+/]/.test(text)) throw invalidCharacter();
  let bytes;
  try {bytes = b64decode(text);} catch {throw invalidCharacter();}
  const parts = [];
  for (let i = 0; i < bytes.length; i += 32768) parts.push(String.fromCharCode(...bytes.subarray(i, i + 32768)));
  return parts.join('');
});
install('btoa', input => {
  const text = String(input), bytes = new Uint8Array(text.length);
  for (let i = 0; i < text.length; i++) {const c = text.charCodeAt(i); if (c > 255) throw invalidCharacter(); bytes[i] = c;}
  return b64encode.call(bytes);
});

export class GuestAbortSignal {
  #listeners = new Map(); aborted = false; reason = undefined; onabort = null;
  addEventListener(type, listener, options = {}) {
    if (type !== 'abort' || listener == null || this.#listeners.has(listener)) return;
    if (this.#listeners.size >= 128) throw new RangeError('Abort listener bound');
    this.#listeners.set(listener, options?.once === true);
  }
  removeEventListener(type, listener) {if (type === 'abort') this.#listeners.delete(listener);}
  throwIfAborted() {if (this.aborted) throw this.reason;}
  _abort(reason) {
    if (this.aborted) return;
    this.aborted = true; this.reason = reason;
    const event = Object.freeze({type: 'abort', target: this});
    for (const [listener, once] of [...this.#listeners]) {
      if (!this.#listeners.has(listener)) continue;
      if (once) this.#listeners.delete(listener);
      if (typeof listener === 'function') listener.call(this, event); else listener.handleEvent(event);
    }
    this.onabort?.call(this, event);
  }
  static abort(reason = new Error('Aborted')) {const signal = new GuestAbortSignal(); signal._abort(reason); return signal;}
}
export class GuestAbortController {
  signal = new GuestAbortSignal();
  abort(reason = new Error('Aborted')) {this.signal._abort(reason);}
}
install('AbortController', GuestAbortController); install('AbortSignal', GuestAbortSignal);

// Transfer is a C-checked ArrayBuffer-only operation: clone all data first,
// validate the complete original transfer set, then detach those exact buffers.
const cloneError = () => {const error = new Error('Value cannot be cloned'); error.name = 'DataCloneError'; return error;};
install('structuredClone', (value, options) => {
  const transfer = Array.from(options?.transfer ?? []);
  if (transfer.length > 128 || new Set(transfer).size !== transfer.length ||
      transfer.some(buffer => !(buffer instanceof ArrayBuffer))) throw cloneError();
  // slice also refuses already detached buffers before any source is detached.
  try {for (const buffer of transfer) ArrayBuffer.prototype.slice.call(buffer, 0, 0);} catch {throw cloneError();}
  const visited = new Map(); let count = 0;
  const clone = item => {
    if (++count > 100000) throw new RangeError('Clone graph bound');
    if (item === null || typeof item !== 'object') {
      if (typeof item === 'function' || typeof item === 'symbol') throw cloneError();
      return item;
    }
    if (visited.has(item)) return visited.get(item);
    let copy;
    if (item instanceof ArrayBuffer) copy = ArrayBuffer.prototype.slice.call(item, 0);
    else if (ArrayBuffer.isView(item)) {
      const buffer = clone(item.buffer);
      copy = item instanceof DataView ? new DataView(buffer, item.byteOffset, item.byteLength)
        : new item.constructor(buffer, item.byteOffset, item.length);
    } else if (item instanceof Date) copy = new Date(item.getTime());
    else if (item instanceof RegExp) copy = new RegExp(item.source, item.flags);
    else if (item instanceof Map) {
      copy = new Map(); visited.set(item, copy);
      for (const [key, entry] of item) copy.set(clone(key), clone(entry));
    } else if (item instanceof Set) {
      copy = new Set(); visited.set(item, copy); for (const entry of item) copy.add(clone(entry));
    } else if (item instanceof Error) {
      copy = new Error(item.message); visited.set(item, copy);
      copy.name = item.name; if ('cause' in item) copy.cause = clone(item.cause);
    }
    else {
      copy = Array.isArray(item) ? new Array(item.length) : {};
      visited.set(item, copy);
      for (const key of Object.keys(item)) Object.defineProperty(copy, key, {value: clone(item[key]), writable: true, enumerable: true, configurable: true});
    }
    visited.set(item, copy); return copy;
  };
  const result = clone(value);
  try {detachBuffers(transfer);} catch {throw cloneError();}
  return result;
});

// Only the trusted adapter invokes these module exports. Guest imports are
// sealed before user code; callbacks are retained inside the existing VM.
export function timerCount() {return pendingTimerCount;}
export function timerDelay() {
  if (!pendingTimerCount) return -1;
  let earliest = Infinity;
  for (let i = 0; i < 128; i++) if (pendingTimers[i] && pendingTimers[i].due < earliest) earliest = pendingTimers[i].due;
  return Math.max(0, Math.ceil(earliest - now()));
}
export function tickTimers() {
  const current = now();
  // Private indexed slots do not trust guest-modifiable Map/iterator methods.
  for (let i = 0; i < 128; i++) {
    const timer = pendingTimers[i];
    if (!timer || timer.due > current) continue;
    if (timer.interval) timer.due = current + timer.delay;
    else {pendingTimers[i] = null; updateTimers(--pendingTimerCount);}
    timer.callback(...timer.args);
  }
}
const schedule = (callback, delay = 0, interval = false, args = []) => {
  if (typeof callback !== 'function') throw new TypeError('Timer requires a function');
  if (pendingTimerCount >= 128 || nextTimer >= 0x7fffffff) throw new RangeError('Timer bound');
  delay = Math.min(0x7fffffff, Math.max(interval ? 1 : 0, Number(delay) || 0));
  const id = ++nextTimer;
  for (let i = 0; i < 128; i++) if (!pendingTimers[i]) {
    pendingTimers[i] = {id, callback, args, delay, interval, due: now() + delay};
    updateTimers(++pendingTimerCount); return id;
  }
  throw new RangeError('Timer bound');
};
install('setTimeout', (callback, delay, ...args) => schedule(callback, delay, false, args));
install('setInterval', (callback, delay, ...args) => schedule(callback, delay, true, args));
const clear = id => {
  id = Number(id);
  for (let i = 0; i < 128; i++) if (pendingTimers[i]?.id === id) {
    pendingTimers[i] = null; updateTimers(--pendingTimerCount); return;
  }
};
install('clearTimeout', clear); install('clearInterval', clear);
install('queueMicrotask', callback => {if (typeof callback !== 'function') throw new TypeError('Expected callback'); Promise.resolve().then(callback);});

// Default-reader Streams subset used by ORIGINAL PDF.js MessageHandler. Pulls
// and cancellation are actual guest Promise jobs, not host asynchronous work.
export class GuestReadableStream {
  #source; #queue = []; #requests = []; #size = 0; #state = 'readable'; #reason;
  #reader = null; #started = false; #pulling = false; #pullAgain = false; #controller;
  #highWater; #measure; #closed = Promise.withResolvers();
  constructor(source = {}, strategy = {}) {
    if (source.type !== undefined) throw new TypeError('Byte streams unavailable');
    this.#source = source; this.#highWater = Number(strategy.highWaterMark ?? 1);
    if (!(this.#highWater >= 0) || !Number.isFinite(this.#highWater)) throw new RangeError('Invalid highWaterMark');
    this.#measure = strategy.size ?? (() => 1);
    this.#closed.promise.catch(() => {});
    const stream = this;
    this.#controller = Object.freeze({
      get desiredSize() {return stream.#state === 'errored' ? null : stream.#highWater - stream.#size;},
      enqueue(value) {stream.#enqueue(value);},
      close() {stream.#finish();},
      error(reason) {stream.#error(reason);},
    });
    Promise.resolve().then(() => source.start?.(this.#controller)).then(() => {
      this.#started = true; this.#pull();
    }, reason => this.#error(reason));
  }
  get locked() {return this.#reader !== null;}
  #enqueue(value) {
    if (this.#state !== 'readable') throw new TypeError('Stream is closed');
    const request = this.#requests.shift();
    if (request) request.resolve({value, done: false});
    else {
      const size = Number(this.#measure(value));
      if (!Number.isFinite(size) || size < 0 || this.#queue.length >= 128) throw new RangeError('Stream queue bound');
      this.#queue.push({value, size}); this.#size += size;
    }
    this.#pull();
  }
  #finish() {
    if (this.#state !== 'readable') throw new TypeError('Stream is closed');
    this.#state = 'closing';
    if (!this.#queue.length) this.#closeNow();
  }
  #closeNow() {
    this.#state = 'closed'; this.#closed.resolve();
    for (const request of this.#requests.splice(0)) request.resolve({value: undefined, done: true});
  }
  #error(reason) {
    if (this.#state !== 'readable' && this.#state !== 'closing') return;
    this.#state = 'errored'; this.#reason = reason; this.#queue = []; this.#size = 0;
    this.#closed.reject(reason); for (const request of this.#requests.splice(0)) request.reject(reason);
  }
  #pull() {
    if (!this.#started || this.#state !== 'readable' || (!this.#requests.length && this.#size >= this.#highWater)) return;
    if (this.#pulling) {this.#pullAgain = true; return;}
    this.#pulling = true;
    Promise.resolve().then(() => this.#source.pull?.(this.#controller)).then(() => {
      this.#pulling = false;
      if (this.#pullAgain) {this.#pullAgain = false; this.#pull();}
    }, reason => {this.#pulling = false; this.#error(reason);});
  }
  async cancel(reason) {
    if (this.locked) throw new TypeError('Stream is locked');
    return this.#cancel(reason);
  }
  async #cancel(reason) {
    if (this.#state === 'errored') throw this.#reason;
    if (this.#state === 'closed') return;
    this.#queue = []; this.#size = 0; this.#closeNow();
    await this.#source.cancel?.(reason);
  }
  getReader(options = {}) {
    if (this.locked || options.mode !== undefined) throw new TypeError('Reader unavailable');
    const stream = this;
    let released = false;
    const requireLive = () => {if (released) throw new TypeError('Reader released');};
    const reader = {
      get closed() {requireLive(); return stream.#closed.promise;},
      read() {
        requireLive();
        if (stream.#queue.length) {
          const {value, size} = stream.#queue.shift(); stream.#size -= size;
          if (!stream.#queue.length && stream.#state === 'closing') stream.#closeNow(); else stream.#pull();
          return Promise.resolve({value, done: false});
        }
        if (stream.#state === 'closed') return Promise.resolve({value: undefined, done: true});
        if (stream.#state === 'errored') return Promise.reject(stream.#reason);
        if (stream.#requests.length >= 128) return Promise.reject(new RangeError('Reader queue bound'));
        const request = Promise.withResolvers(); stream.#requests.push(request); stream.#pull(); return request.promise;
      },
      cancel(reason) {requireLive(); return stream.#cancel(reason);},
      releaseLock() {
        requireLive();
        if (stream.#requests.length) throw new TypeError('Pending reads');
        released = true; stream.#reader = null;
      },
    };
    this.#reader = reader; return reader;
  }
  async *values({preventCancel = false} = {}) {
    const reader = this.getReader(); let completed = false;
    try {while (true) {const next = await reader.read(); if (next.done) {completed = true; return;} yield next.value;}}
    finally {try {if (!completed && !preventCancel) await reader.cancel();} finally {reader.releaseLock();}}
  }
  [Symbol.asyncIterator]() {return this.values();}
}
install('ReadableStream', GuestReadableStream);

// Evaluated ONLY inside the pinned QuickJS guest. No host objects or exports.
// Original codeSandboxFunctionBody ABI and limits; trusted libraries are passed
// as guest values, never source interpolated from user-controlled input.
const Encoder = TextEncoder, Decoder = TextDecoder;
const encode = text => new Encoder().encode(text);
const rpc = globalThis.__ub_rpc;
const beginUser = globalThis.__ub_begin_user;
delete globalThis.__ub_rpc;
delete globalThis.__ub_begin_user;
const clock = Date.now.bind(Date);
const AsyncFunction = Object.getPrototypeOf(async function() {}).constructor;
const parse = JSON.parse.bind(JSON), stringify = JSON.stringify.bind(JSON);
// Original app inputs are canonical base64. Native guest conversion avoids an
// intermediate binary string without changing the bytes or output wire ABI.
const from64 = Uint8Array.fromBase64.bind(Uint8Array);
const base64 = Uint8Array.prototype.toBase64;
const to64 = value => base64.call(value);

export async function runCell(request, {PDFJS, XLSX, UnboundCode}) {
  const started = clock(), entries = [], outputs = [];
  const inputs = request.inputs;
  let consoleBytes = 0, consoleWireBytes = 4, outputBytes = 0;
  const consoleLimit = request.rpc ? 5_000_000 : 32768;
  // Bound allocations independently of text: empty entries still cost memory,
  // JSON punctuation, and stdout separators. Account for both wire copies.
  const consoleEntryLimit = 1024, consoleWireLimit = consoleLimit * 2 + 65536;
  const asText = x => {
    try { return typeof x === 'string' ? x : stringify(x) ?? String(x); }
    catch { return '[unserializable]'; }
  };
  const console = {};
  for (const level of ['log', 'info', 'warn', 'error']) console[level] = (...args) => {
    // A full console never serializes, so user toJSON or getters do not run.
    if (entries.length >= consoleEntryLimit || consoleBytes + (entries.length ? 1 : 0) >= consoleLimit) return;
    // Serializing can run user code (toJSON, getters) that logs re-entrantly.
    // Read every bound only after the text exists, then check and charge it
    // without touching another user value.
    let value = args.map(asText).join(' ');
    if (entries.length >= consoleEntryLimit) return;
    const separator = entries.length ? 1 : 0;
    const remaining = consoleLimit - consoleBytes - separator;
    if (remaining <= 0) return;
    let bytes = encode(value), valueBytes = bytes.length;
    // The guest encoder is interpreted JS, so a 5MB entry pays for every pass:
    // track byte counts instead of re-encoding the text to measure it.
    const truncate = maximum => {
      if (maximum <= 11) return false;
      // Encoder output is valid UTF8: cut before a split code point.
      let end = Math.min(maximum - 11, bytes.length);
      while (end > 0 && (bytes[end] & 0xc0) === 0x80) end--;
      value = new Decoder('utf-8', {fatal: true}).decode(bytes.subarray(0, end)) + '[truncated]';
      valueBytes = end + 11;
      return true;
    };
    if (bytes.length > remaining && !truncate(remaining)) return;
    // {"level":"<level>","text":<text>} adds 20 ASCII bytes plus the level.
    const wireCost = () => {
      const text = encode(stringify(value)).length;
      return text + level.length + 20 + separator + (request.rpc ? text - 2 + separator * 2 : 0);
    };
    let cost = wireCost();
    const wireRemaining = consoleWireLimit - consoleWireBytes;
    if (cost > wireRemaining) {
      // A byte can expand to six JSON escape bytes in each of the two copies.
      // Reserve punctuation separately, then truncate only on UTF8 boundaries.
      bytes = encode(value);
      if (!truncate(Math.floor((wireRemaining - 64) / 12))) return;
      cost = wireCost();
      if (cost > wireRemaining) return;
    }
    consoleBytes += valueBytes + separator;
    consoleWireBytes += cost;
    entries.push({level, text: value});
  };
  const find = name => {
    const file = inputs.find(x => x.name === name);
    if (!file) throw new Error('Input file not found');
    return from64(file.base64);
  };
  const dec = new Decoder('utf-8', {fatal: true});
  const ub = Object.freeze({
    files: Object.freeze(inputs.map(x => Object.freeze({name: x.name, mime_type: x.mime_type, bytes: x.bytes}))),
    readBytes: async name => find(name),
    readText: async name => dec.decode(find(name)),
    readJson: async name => parse(dec.decode(find(name))),
    writeFile: (name, content, mimeType) => {
      if (request.rpc) throw new Error('Use tools.write_file in execute_code');
      if (outputs.length >= 10) throw new Error('Too many output files');
      if (typeof name !== 'string') throw new TypeError('File name must be text');
      name = name.replaceAll('\\', '/').split('/').pop().replace(/[\x00-\x1f\x7f]/g, '').trim();
      if (!name || name === '.' || name === '..' || name.length > 120) throw new Error('Invalid output file name');
      const isText = typeof content === 'string';
      if (!isText && !(content instanceof Uint8Array)) throw new TypeError('Content must be text or Uint8Array');
      const bytes = isText ? encode(content) : content;
      if (outputBytes + bytes.length > 10 * 1024 * 1024) throw new Error('Output files exceed 10 MB');
      outputBytes += bytes.length;
      const mime = typeof mimeType === 'string' && mimeType.length <= 100 && /^[a-z0-9.+-]+\/[a-z0-9.+-]+$/i.test(mimeType)
        ? mimeType : (isText ? 'text/plain' : 'application/octet-stream');
      outputs.push({name, mime_type: mime, bytes: bytes.length, base64: to64(bytes), is_text: isText});
    },
  });
  Object.defineProperty(globalThis, 'ub', {value: ub, writable: false, configurable: false});
  const tools = request.rpc ? Object.freeze(new Proxy({}, {get: (_, name) => async args => {
    if (typeof name !== 'string' || !args || typeof args !== 'object' || Array.isArray(args))
      throw new TypeError('Tool arguments must be an object');
    const reply = await rpc(name, args);
    if (reply && reply.error) throw new Error(String(reply.error));
    return reply;
  }})) : undefined;
  const print = (...args) => console.log(...args);
  // PDF.js diagnostic output uses this same bounded guest console.
  Object.defineProperty(globalThis, 'console', {value: console, writable: false, configurable: false});
  try {
    const execute = new AsyncFunction('ub', 'console', 'tools', 'print', 'PDFJS', 'XLSX', 'UnboundCode', request.code);
    // Seal the trusted module registry before ANY user code can import modules.
    beginUser();
    let result = await execute(ub, console, tools, print, PDFJS, XLSX, UnboundCode);
    const serialized = stringify(result);
    if (serialized === undefined) result = null;
    else if (encode(serialized).length > 32768) result = '[truncated: result exceeded 32 KB]';
    else result = parse(serialized);
    return {ok: true, result, console: entries, stdout: request.rpc ? entries.map(x => x.text).join('\n') : null,
      output_files: outputs, elapsed_ms: clock() - started, timed_out: false};
  } catch (error) {
    const stack = String(error?.stack ?? '');
    // Pinned QuickJS AsyncFunction adds exactly TWO constructor header lines.
    // Runtime frames and syntax errors both identify that source as <input>.
    // Publish only bounded numeric metadata; never expose stack or source text.
    const guestFrame = stack.match(/^\s+at (?:[^\n()]+ \()?<input>:(\d+):(\d+)\)?$/m);
    const legacyFrame = guestFrame ? null : stack.match(/<anonymous>:(\d+):(\d+)/);
    const match = guestFrame ?? legacyFrame;
    const headerLines = guestFrame ? 2 : 3;
    return {ok: false, result: null, console: entries, stdout: request.rpc ? entries.map(x => x.text).join('\n') : null,
      output_files: [], elapsed_ms: clock() - started, timed_out: false,
      error: {name: String(error?.name ?? 'Error').slice(0, 80), message: String(error?.message ?? error).slice(0, 600),
        ...(match ? {line: Math.max(1, Number(match[1]) - headerLines), column: Number(match[2])} : {})}};
  }
}

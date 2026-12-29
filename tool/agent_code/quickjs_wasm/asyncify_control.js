/* Emscripten JS library; trusted worker only, never installed in guest global.
 * Coupled to pinned4.0.15 libasync.js SHA4ab8a4e4 (source manifest records it).
 * No browser/native retirement receipt is synthesized here.
 */
addToLibrary({
  $ubOwnedControl__deps: ['$Asyncify'],
  $ubOwnedControl: {
    bound: null,
    bind(owner) {
      if (this.bound) {
        if (this.bound.owner !== owner) throw new Error('foreign_control_owner');
        return this.bound;
      }
      const config = Module['ownedControl'];
      if (!config || !Number.isSafeInteger(owner) || owner <= 0 ||
          config.owner !== owner || typeof config.nonce !== 'string' ||
          !/^[a-f0-9]{32,64}$/.test(config.nonce) ||
          typeof config.isEligible !== 'function' ||
          typeof config.notify !== 'function' ||
          typeof config.onControls !== 'function') throw new Error('control_configuration_refused');
      const state = {
        owner, nonce: config.nonce, sequence: 0, request: null,
        parked: false, cancelled: false, wake: null, lastYield: performance.now(),
        config, seenRpc: new Set(),
      };
      this.bound = state;
      const resume = (sequence) => {
        if (state.cancelled || sequence !== state.sequence) return false;
        state.request = null;
        state.parked = false; // revoke refund before actual rewind
        const wake = state.wake;
        state.wake = null;
        if (wake) queueMicrotask(() => wake(0));
        return true;
      };
      config.onControls(Object.freeze({
        requestPause: (sequence) => {
          if (state.cancelled || !Number.isSafeInteger(sequence) ||
              sequence <= state.sequence || sequence > 0x7fffffff || !config.isEligible()) return false;
          state.sequence = sequence;
          state.request = sequence;
          return true;
        },
        resume,
        cancel: () => {
          if (state.cancelled) return;
          state.cancelled = true;
          state.request = null;
          state.parked = false;
          const wake = state.wake;
          state.wake = null;
          if (wake) queueMicrotask(() => wake(1));
        },
        snapshot: () => Object.freeze({
          owner, nonce: state.nonce, sequence: state.sequence,
          parked: state.parked, cancelled: state.cancelled,
        }),
      }));
      return state;
    },
    checkpoint(owner, wake) {
      const state = this.bind(owner);
      if (state.cancelled) { wake(1); return; }
      const now = performance.now();
      if (state.request === null && now - state.lastYield < 16) { wake(0); return; }
      if (state.wake) throw new Error('overlapping_checkpoint');
      state.lastYield = now;
      state.wake = wake;
      // The first task executes only after the original import/export unwind.
      // It inspects the actual pinned Asyncify state, never merely import entry.
      setTimeout(() => {
        if (state.wake !== wake) return;
        if (Asyncify.state !== Asyncify.State.Normal || !Asyncify.currData ||
            Asyncify.exportCallStack.length !== 0) {
          state.cancelled = true; state.parked = false; state.wake = null;
          state.config.notify(Object.freeze({category: 'checkpoint_unproved', owner, nonce: state.nonce}));
          // Reentering compiled code in an unproved state would be unsafe.
          // Retain the original suspended operation; actual worker owner cleans it.
          return;
        }
        if (state.cancelled) { state.wake = null; wake(1); return; }
        if (state.request !== null && state.config.isEligible()) {
          state.parked = true;
          state.config.notify(Object.freeze({
            category: 'parked', owner, nonce: state.nonce,
            sequence: state.request, asyncifyUnwound: true,
          }));
          return;
        }
        state.request = null; state.wake = null; wake(0);
      }, 0);
    },
  },
  ub_control_checkpoint__deps: ['$ubOwnedControl', '$Asyncify'],
  ub_control_checkpoint__async: true,
  ub_control_checkpoint: (owner) => Asyncify.handleSleep((wake) => ubOwnedControl.checkpoint(owner, wake)),
  // Arguments may contain guest bytes; fatal handling uses only fixed categories.
  $ubNativeFault: (reason) => {
    const config = Module['ownedControl'];
    if (config && typeof config.notify === 'function') {
      config.notify(Object.freeze({category: 'native_fault', reason}));
    }
    throw new Error('owned_native_fault:' + reason);
  },
  __assert_fail__deps: ['$ubNativeFault'],
  __assert_fail: (condition, filename, line, func) => ubNativeFault('assertion'),
  _abort_js__deps: ['$ubNativeFault'],
  _abort_js: () => ubNativeFault('abort'),
  __handle_stack_overflow__deps: ['$ubNativeFault'],
  __handle_stack_overflow: (requested) => ubNativeFault('stack_overflow'),
  fd_close__deps: ['$ubNativeFault'],
  fd_close: (fd) => ubNativeFault('unsupported_fd_close'),
  // Exact pinned no-filesystem WASI ESPIPE outcome; no file capability.
  fd_seek__deps: [],
  fd_seek: (fd, offset, whence, result) => 70,
  fd_write__deps: [],
  // Preserve a categorical native diagnostic without forwarding guest bytes.
  // Core code has no guest std/os. This narrow libc sink has no OS file access.
  fd_write: (fd, iov, count, written) => {
    if ((fd !== 1 && fd !== 2) || count < 0 || count > 128 ||
        iov < 0 || iov % 4 !== 0 || iov + count * 8 > HEAPU8.length ||
        written < 0 || written % 4 !== 0 || written + 4 > HEAPU8.length) return 8;
    let bytes = 0;
    for (let index = 0; index < count; index++) {
      const base = HEAPU32[(iov + index * 8) >>> 2];
      const length = HEAPU32[(iov + index * 8 + 4) >>> 2];
      if (base + length > HEAPU8.length) return 21;
      bytes += length;
      if (bytes > 20 * 1024 * 1024) return 21;
    }
    const config = Module['ownedControl'];
    if (!config || typeof config.notify !== 'function') throw new Error('native_diagnostic_owner_missing');
    HEAPU32[written >>> 2] = bytes;
    config.notify(Object.freeze({category: 'native_diagnostic', fd, bytes}));
    return 0;
  },
  ub_emit_rpc__deps: ['$ubOwnedControl', '$UTF8ToString'],
  ub_emit_rpc: (owner, id, tool, toolLength, json, jsonLength) => {
    const state = ubOwnedControl.bind(owner);
    if (state.cancelled || id < 1 || id > 50 || toolLength < 1 || toolLength > 128 ||
        jsonLength < 0 || jsonLength > 20 * 1024 * 1024 ||
        tool < 0 || json < 0 || tool + toolLength >= HEAPU8.length || json + jsonLength >= HEAPU8.length ||
        HEAPU8[tool + toolLength] !== 0 || HEAPU8[json + jsonLength] !== 0) return 0;
    const config = state.config;
    if (typeof config.onRpc !== 'function' || state.seenRpc.has(id) || state.seenRpc.size >= 50) return 0;
    state.seenRpc.add(id);
    // Copy from validated memory before crossing the host async boundary.
    const name = UTF8ToString(tool, toolLength);
    const argumentsJson = UTF8ToString(json, jsonLength);
    return config.onRpc(Object.freeze({owner, nonce: state.nonce, id, tool: name, argumentsJson})) === true ? 1 : 0;
  },
});

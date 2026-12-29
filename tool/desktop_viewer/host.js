// Local-only RFB renderer. Keys and transport authority never enter this realm.
import RFB from 'novnc/core/rfb.js';
import Keysyms from 'novnc/core/input/keysymdef.js';
import { initLogging } from 'novnc/core/util/logging.js';
initLogging('none');
const MAX = 65536, CAP = 1048576;
let activeBytes;
let rfb, channel, stopped = false, sending = false, queued = 0;
const queue = [];
const bridge = (...args) => window.flutter_inappwebview.callHandler(...args);
const fail = () => {
  if (stopped) return;
  window.desktopClear();
  void bridge('desktopStatus', 'failed');
};
window.desktopClear = () => {
  stopped = true;
  const input = document.getElementById('keyboard');
  input.value = ''; input.blur();
  activeBytes?.fill(0); activeBytes = null;
  for (const bytes of queue) bytes.fill(0);
  queue.length = 0; queued = 0;
  const canvases = new Set([...document.querySelectorAll('canvas'),
    rfb?._canvas, rfb?._display?._backbuffer]);
  if (rfb?._display) {
    for (const action of rfb._display._renderQ) action.data?.fill(0);
    rfb._display._renderQ.length = 0;
  }
  if (rfb) { rfb.viewOnly = true; rfb.disconnect(); }
  if (rfb?._sock?._rQ) rfb._sock._rQ.fill(0);
  if (rfb?._sock?._sQ) rfb._sock._sQ.fill(0);
  for (const canvas of canvases) {
    if (!canvas) continue;
    canvas.getContext('2d')?.clearRect(0, 0, canvas.width, canvas.height);
    canvas.width = canvas.height = 0;
  }
  document.getElementById('screen').replaceChildren();
  rfb = channel = null;
};
async function drain() {
  if (sending || stopped) return;
  sending = true;
  try {
    while (queue.length && !stopped) {
      const bytes = queue.shift(); activeBytes = bytes;
      let binary = '';
      for (const byte of bytes) binary += String.fromCharCode(byte);
      const accepted = await bridge('desktopRfb', btoa(binary));
      queued = Math.max(0, queued - bytes.length); bytes.fill(0); activeBytes = null;
      if (accepted !== true) { fail(); break; }
    }
  } catch (error) { fail(); }
  finally { sending = false; }
}
window.desktopStart = control => {
  if (rfb || stopped || typeof control !== 'boolean') return false;
  channel = {
    readyState: 1, protocol: '', binaryType: 'arraybuffer',
    onopen: null, onerror: null, onmessage: null, onclose: null,
    close() { this.readyState = 3; },
    send(data) {
      if (stopped) return;
      const bytes = new Uint8Array(data);
      if (bytes.length > MAX || queued + bytes.length > CAP) { fail(); return; }
      queue.push(bytes.slice()); queued += bytes.length;
      void drain();
    }
  };
  rfb = new RFB(document.getElementById('screen'), channel, {shared: true});
  rfb.viewOnly = !control;
  rfb.scaleViewport = true;
  rfb.resizeSession = false;
  rfb.clipboardPasteFrom = () => {};
  // Restrict negotiation too; Dart filters bytes independently.
  rfb._sendEncodings = function() {
    RFB.messages.clientEncodings(this._sock, [1, 0, -223, -224]);
  };
  rfb.addEventListener('disconnect', fail);
  rfb.addEventListener('securityfailure', fail);
  return true;
};
window.desktopReceive = encoded => {
  if (stopped || !channel || typeof encoded !== 'string' || encoded.length > 87384) return false;
  try {
    const text = atob(encoded);
    if (text.length > MAX || rfb._sock.rQlen() + text.length > CAP) {
      fail(); return false;
    }
    const bytes = Uint8Array.from(text, c => c.charCodeAt(0));
    channel.onmessage({data: bytes.buffer});
    bytes.fill(0);
    return true;
  } catch (error) { fail(); return false; }
};
window.addEventListener('error', fail);
window.addEventListener('unhandledrejection', fail);
for (const name of ['copy', 'cut', 'paste', 'contextmenu', 'dragstart']) {
  window.addEventListener(name, event => event.preventDefault(), true);
}
const ready = () => void bridge('desktopStatus', 'ready');
if (window.flutter_inappwebview?.callHandler) ready();
else window.addEventListener('flutterInAppWebViewPlatformReady', ready, {once:true});

const keyboard = document.getElementById('keyboard');
window.desktopKeyboard = label => {
  if (stopped || !rfb || rfb.viewOnly || typeof label !== 'string' || label.length > 200) return false;
  keyboard.setAttribute('aria-label', label);
  keyboard.value = ' '; keyboard.focus(); keyboard.setSelectionRange(1, 1);
  return true;
};
keyboard.addEventListener('keydown', event => {
  if (event.isComposing) return;
  if (event.key === 'Enter' || event.key === 'Tab') {
    event.preventDefault();
    if (!stopped && rfb && !rfb.viewOnly) rfb.sendKey(event.key === 'Enter' ? 0xff0d : 0xff09, null);
  }
});
keyboard.addEventListener('input', event => {
  if (stopped || !rfb || rfb.viewOnly) { keyboard.value = ''; return; }
  if (keyboard.value.length > 257) { fail(); return; }
  if (event.isComposing) return;
  if (event.inputType === 'deleteContentBackward') rfb.sendKey(0xff08, null);
  else if (event.inputType === 'insertFromPaste' || event.inputType === 'insertFromDrop') {
    keyboard.value = ' '; return;
  } else {
    const text = event.data ?? keyboard.value.slice(1);
    if (text.length > 256) { fail(); return; }
    for (const char of text) rfb.sendKey(Keysyms.lookup(char.codePointAt(0)), null);
  }
  keyboard.value = ' '; keyboard.setSelectionRange(1, 1);
});

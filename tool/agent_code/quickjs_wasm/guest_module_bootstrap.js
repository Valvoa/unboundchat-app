// Trusted fixed-name guest bootstrap. Imported before any untrusted cell runs.
import './guest_streams.js';
import {runCell} from './guest_abi.js';
import {pdfNamespace} from './guest_pdf_host.js';
export {timerCount, timerDelay, tickTimers} from './guest_streams.js';

export async function runRequest(request) {
  if (!request || typeof request.code !== 'string' || !request.code.length || request.code.length > 40000 ||
      typeof request.rpc !== 'boolean' || !Array.isArray(request.inputs) || request.inputs.length > 10 ||
      typeof request.pdf !== 'boolean' || typeof request.xlsx !== 'boolean' || typeof request.stdlib !== 'boolean')
    throw new TypeError('Guest request refused');
  let total = 0;
  for (const input of request.inputs) {
    if (!input || typeof input.name !== 'string' || !input.name.length || input.name.length > 120 ||
        input.name === '.' || input.name === '..' || /[\\/\x00-\x1f\x7f]/.test(input.name) || input.name.trim() !== input.name ||
        typeof input.mime_type !== 'string' || typeof input.base64 !== 'string' ||
        !Number.isSafeInteger(input.bytes) || input.bytes < 0) throw new TypeError('Guest input refused');
    total += input.bytes;
    if (total > 20 * 1024 * 1024 || input.base64.length > Math.ceil(input.bytes / 3) * 4 ||
        Uint8Array.fromBase64(input.base64).length !== input.bytes) throw new TypeError('Guest input bound');
  }
  let PDFJS, XLSX, UnboundCode;
  if (request.pdf) {
    const worker = await import('pdf.worker.mjs');
    const main = await import('pdf.mjs');
    PDFJS = pdfNamespace(main, worker.WorkerMessageHandler);
  }
  if (request.xlsx) XLSX = (await import('xlsx.full.min.js')).XLSX;
  if (request.stdlib) UnboundCode = (await import('stdlib.js')).UnboundCode;
  return runCell(request, {PDFJS, XLSX, UnboundCode});
}

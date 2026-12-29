// Trusted bytes-only PDF.js entrypoint. Never install ub/tool/user-code bindings.
const SOURCE_BYTES = 25 * 1024 * 1024;
const TEXT_UNITS = 25 * 1024 * 1024;
const TEXT_BYTES = 3 * TEXT_UNITS;
const CHUNK_UNITS = 16384;

export async function extractFixedPdf({ bytes, pdf, pdfWorker }, emit) {
  const encoder = new TextEncoder();
  let frames = 0, units = 0, byteCount = 0, pages = 0, hasText = false;
  let moduleUrl, workerUrl, task, reader;
  let category = 'malformed';
  const emitText = async text => {
    for (let start = 0; start < text.length;) {
      let end = Math.min(text.length, start + CHUNK_UNITS);
      if (end < text.length && text.charCodeAt(end - 1) >= 0xd800 &&
          text.charCodeAt(end - 1) <= 0xdbff) end--;
      const part = text.slice(start, end), size = encoder.encode(part).length;
      if (units + part.length > TEXT_UNITS || byteCount + size > TEXT_BYTES) {
        const error = new Error('bounded_text'); error.name = 'FixedPdfTooLarge'; throw error;
      }
      const frame = { type: 'pdf_chunk', index: frames, text: part,
        utf16: part.length, utf8: size };
      if (size > 65536 || encoder.encode(JSON.stringify(frame)).length > 524288) {
        throw new Error('bounded_frame');
      }
      // One in-flight frame: actual consumer acknowledgement provides backpressure.
      await emit(frame);
      frames++; units += part.length; byteCount += size;
      start = end;
    }
  };
  // Keep one bounded frame in flight, without a round trip per PDF item
  // (including single-character items and line breaks).
  let pendingText = '';
  const flushText = async () => {
    if (!pendingText) return;
    await emitText(pendingText);
    pendingText = '';
  };
  const chunk = async text => {
    for (let start = 0; start < text.length;) {
      let end = Math.min(text.length, start + CHUNK_UNITS - pendingText.length);
      if (end < text.length && text.charCodeAt(end - 1) >= 0xd800 &&
          text.charCodeAt(end - 1) <= 0xdbff) end--;
      if (end === start) {
        await flushText();
        continue;
      }
      pendingText += text.slice(start, end);
      start = end;
      if (pendingText.length >= CHUNK_UNITS - 1) await flushText();
    }
  };
  try {
    if (!(bytes instanceof Uint8Array) || bytes.length > SOURCE_BYTES) {
      category = 'tooLarge';
    } else {
      if (typeof Promise.withResolvers !== 'function' || typeof Worker !== 'function') {
        const error = new Error('unsupported_runtime'); error.name = 'FixedPdfUnsupported'; throw error;
      }
      moduleUrl = URL.createObjectURL(new Blob([pdf], { type: 'text/javascript' }));
      workerUrl = URL.createObjectURL(new Blob([pdfWorker], { type: 'text/javascript' }));
      const PDFJS = await import(moduleUrl);
      if (PDFJS.version !== '5.6.205') throw new Error('unsupported_parser');
      PDFJS.GlobalWorkerOptions.workerSrc = workerUrl;
      task = PDFJS.getDocument({ data: bytes, useWorkerFetch: false,
        disableAutoFetch: true, disableRange: true, disableStream: true,
        isEvalSupported: false, disableFontFace: true, useSystemFonts: false,
        enableXfa: false, useWasm: false, isOffscreenCanvasSupported: false,
        isImageDecoderSupported: false, stopAtErrors: true, verbosity: 0 });
      const document = await task.promise;
      pages = document.numPages;
      for (let pageNumber = 1; pageNumber <= pages; pageNumber++) {
        const page = await document.getPage(pageNumber);
        reader = page.streamTextContent({ includeMarkedContent: false }).getReader();
        let lastWasEol = true;
        try {
          while (true) {
            const next = await reader.read();
            if (next.done) break;
            for (const item of next.value.items) {
              if (typeof item.str !== 'string') continue;
              hasText ||= item.str.trim().length > 0;
              await chunk(item.str);
              if (item.hasEOL) await chunk('\n');
              lastWasEol = item.hasEOL === true;
            }
          }
        } finally {
          await reader.cancel(); reader = undefined;
          page.cleanup();
        }
        if (pageNumber < pages) await chunk(lastWasEol ? '\n' : '\n\n');
      }
      await flushText();
      category = hasText ? 'complete' : 'empty';
    }
  } catch (error) {
    category = error?.name === 'PasswordException' ? 'encrypted'
      : error?.name === 'FixedPdfTooLarge' ? 'tooLarge'
      : error?.name === 'FixedPdfUnsupported' || error?.name === 'UnknownErrorException' || error?.message === 'unsupported_parser'
        ? 'unsupportedResource' : 'malformed';
  } finally {
    // Cleanup failure cannot promote partial text to a successful terminal frame.
    try {
      if (reader) await reader.cancel();
    } finally {
      try {
        if (task) await task.destroy();
      } finally {
        if (moduleUrl) URL.revokeObjectURL(moduleUrl);
        if (workerUrl) URL.revokeObjectURL(workerUrl);
      }
    }
  }
  return { type: 'pdf_done', category, frames, utf16: units, utf8: byteCount, pages };
}

import { fileURLToPath as capturedFileURLToPath } from 'node:url';
const capturedFixtureRoot = capturedFileURLToPath(new URL('.', import.meta.url)).replace(/\/$/, '');
let hostDialogTriggered = false;
let heldCommandOccurrence = 0;
import { isAbsolute, join } from 'node:path';
import { createHash, randomUUID } from 'node:crypto';
import { mkdir, mkdtemp, rm, unlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { TextDecoder } from 'node:util';
import { stat } from 'node:fs/promises';

const MAX_INPUT_BYTES = 256 * 1024;
const MAX_OUTPUT_BYTES = 12 * 1024 * 1024;
const MAX_SCREENSHOT_BYTES = 8 * 1024 * 1024;
const AUTHORIZATION_TIMEOUT_MS = 5_000;
// Playwright's own launch default, made explicit so a caller can bound its
// wait for the `initialize` verdict above it (test/support.mjs mirrors it).
const LAUNCH_TIMEOUT_MS = 30_000;
const NAVIGATION_TIMEOUT_MS = 15_000;
const ACTIVATION_SETTLE_MS = 500;
const SHUTDOWN_TIMEOUT_MS = 2_500;
const BRIDGE_WORLD = 'unboundAgent';

const SAFE_TOKEN = /^[a-z][a-z0-9_]{0,63}$/;
const BRIDGE_NAME = /^[A-Za-z0-9_]{1,128}$/;
const ELEMENT_ID = /^[A-Za-z0-9_.:-]{1,120}$/;
const HTTP_URL = /^https?:\/\//i;
const OWN = Object.prototype.hasOwnProperty;

let browser;
let chromium;
let browserSession;
let context;
let page;
let pageSession;
let bridgeName;
let agentName;
let interactiveMode = false;
const authorizedHosts = new Map();
const frameNames = new Map();
let nextFrameName = 0;
let pendingDialog;
let popupNavigation;
let initialized = false;
let initializeAttempted = false;
let closing = false;
let closeStarted;
let outputChain = Promise.resolve();
let commandRunning = false;
let authorizationCounter = 0;
let navigationBlockSequence = 0;
let lastPrimaryNavigationBlock;
let primaryMainFrameId;
let primaryDocumentUrl;
let primaryDocumentLoaderId;
let primaryDocumentEpoch = 0;
let primaryNavigationEpoch = 0;
const blockedPrimaryNavigations = new Set();
let navigationSettlementFailed = false;
let approvedSubmit;
let liveAttached = false;
let userTakeover = false;
const completedDownloads = [];
const downloadTasks = new Set();
const requestMethods = new Map();
const documentRequests = new Map();
let downloadDirectory;

const queuedCommands = [];
const SCREENSHOT_TIMEOUT_MS = 2500;
let lastCommandId = 0;
const pendingAuthorizations = new Map();
const networkTasks = new Set();
const backgroundTasks = new Set();
const primaryFrameIds = new Set();
const navigationBlockWaiters = new Set();
const dialogWaiters = new Set();
const frameDocs = new Map();
const consoleMessages = [];
const jsErrors = [];

function ringAdd(ring, item) {
  ring.push(item);
  if (ring.length > 100) ring.shift();
}

class DriverError extends Error {
  constructor(code, reason) {
    super(code);
    this.code = code;
    this.reason = reason;
  }
}

function isPlainObject(value) {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) {
    return false;
  }
  const prototype = Object.getPrototypeOf(value);
  return prototype === Object.prototype || prototype === null;
}

function hasOnlyKeys(value, required, optional = []) {
  if (!isPlainObject(value)) return false;
  const allowed = new Set([...required, ...optional]);
  const keys = Object.keys(value);
  return required.every((key) => OWN.call(value, key)) &&
    keys.every((key) => allowed.has(key));
}

function validSafeToken(value) {
  return typeof value === 'string' && SAFE_TOKEN.test(value);
}

function errorPayload(error) {
  if (error instanceof DriverError) {
    return {
      code: error.code,
      ...(validSafeToken(error.reason) ? { reason: error.reason } : {}),
    };
  }
  return { code: 'browser_navigation_failed' };
}

function enqueueOutput(value, fallbackId) {
  let line;
  try {
    line = `${JSON.stringify(value)}\n`;
  } catch {
    line = '';
  }
  if (!line || Buffer.byteLength(line) > MAX_OUTPUT_BYTES) {
    if (!Number.isSafeInteger(fallbackId) || fallbackId <= 0) {
      void shutdown('output_limit');
      return Promise.resolve(false);
    }
    line = `${JSON.stringify({
      id: fallbackId,
      error: { code: 'browser_navigation_failed', reason: 'output_too_large' },
    })}\n`;
  }
  outputChain = outputChain.then(() => new Promise((resolve) => {
    if (process.stdout.destroyed || process.stdout.writableEnded) {
      resolve(false);
      return;
    }
    if (process.stdout.write(line, 'utf8')) {
      resolve(true);
      return;
    }
    const done = () => {
      process.stdout.off('drain', onDrain);
      process.stdout.off('error', onError);
    };
    const onDrain = () => {
      done();
      resolve(true);
    };
    const onError = () => {
      done();
      resolve(false);
    };
    process.stdout.once('drain', onDrain);
    process.stdout.once('error', onError);
  })).catch(() => false);
  return outputChain;
}

function emitDiagnostic(token) {
  if (!closing && validSafeToken(token) && !process.stderr.destroyed) {
    process.stderr.write(`${token}\n`);
  }
}

function sendResult(id, result) {
  return enqueueOutput({ id, result }, id);
}

function sendError(id, error) {
  return enqueueOutput({ id, error: errorPayload(error) }, id);
}

function invalidRequest(reason = undefined) {
  return new DriverError('browser_invalid_request', reason);
}

function navigationFailure(reason = undefined) {
  return new DriverError('browser_navigation_failed', reason);
}

function assertOpen() {
  if (closing) throw navigationFailure('closed');
  if (navigationSettlementFailed) throw navigationFailure('navigation_settlement_failed');
}

function validCommand(value) {
  return hasOnlyKeys(value, ['id', 'method', 'params']) &&
    Number.isSafeInteger(value.id) && value.id > 0 &&
    typeof value.method === 'string' && value.method.length > 0 &&
    value.method.length <= 64 && isPlainObject(value.params);
}

function validAuthorization(value) {
  return hasOnlyKeys(value, ['authorization', 'allow'], ['reason']) &&
    typeof value.authorization === 'string' &&
    value.authorization.length > 0 && value.authorization.length <= 80 &&
    typeof value.allow === 'boolean' &&
    (!OWN.call(value, 'reason') || validSafeToken(value.reason));
}

function recoverLeadingId(text) {
  const match = /^\s*\{\s*"id"\s*:\s*([1-9][0-9]{0,15})(?:\s*[,}])/.exec(text);
  if (!match) return undefined;
  const id = Number(match[1]);
  return Number.isSafeInteger(id) ? id : undefined;
}

function rejectMalformed(prefix) {
  const id = recoverLeadingId(prefix);
  if (id !== undefined) {
    void sendError(id, invalidRequest());
  } else {
    emitDiagnostic('browser_invalid_request');
  }
}

function handleAuthorizationInput(value) {
  const requestId = typeof value.authorization === 'string'
    ? value.authorization
    : undefined;
  const pending = requestId === undefined
    ? undefined
    : pendingAuthorizations.get(requestId);
  if (!pending) {
    emitDiagnostic('browser_invalid_request');
    return;
  }
  pendingAuthorizations.delete(requestId);
  clearTimeout(pending.timer);
  if (!validAuthorization(value)) {
    pending.resolve({ allow: false, reason: 'authorization_invalid' });
    return;
  }
  pending.resolve({
    allow: value.allow === true,
    reason: value.allow === true
      ? undefined
      : (value.reason ?? 'policy_denied'),
  });
}

function handleInputValue(value) {
  if (isPlainObject(value) && OWN.call(value, 'authorization')) {
    handleAuthorizationInput(value);
    return;
  }
  if (!validCommand(value)) {
    const id = isPlainObject(value) && Number.isSafeInteger(value.id) && value.id > 0
      ? value.id
      : undefined;
    if (id !== undefined) void sendError(id, invalidRequest());
    else emitDiagnostic('browser_invalid_request');
    return;
  }
  if (value.id <= lastCommandId) {
    void sendError(value.id, invalidRequest('duplicate_id'));
    return;
  }
  lastCommandId = value.id;
  if (value.method === 'close') {
    if (!hasOnlyKeys(value.params, [])) {
      void sendError(value.id, invalidRequest());
      return;
    }
    void closeFromCommand(value.id);
    return;
  }
  if (value.method === 'answerDialog' || value.method === 'dialogState') {
    void (async () => { await instrumentDeclared(value); return executeCommand(value.method, value.params); })().then(
      (result) => sendResult(value.id, result),
      (error) => sendError(value.id, error),
    );
    return;
  }
  if (closing) {
    void sendError(value.id, navigationFailure('closed'));
    return;
  }
  if (queuedCommands.length >= 32) {
    void sendError(value.id, invalidRequest('queue_limit'));
    return;
  }
  queuedCommands.push(value);
  void drainCommands();
}

function handleLine(lineBytes, prefix, oversized) {
  if (oversized) {
    rejectMalformed(prefix);
    return;
  }
  let text;
  try {
    text = new TextDecoder('utf-8', { fatal: true }).decode(lineBytes);
  } catch {
    rejectMalformed(prefix);
    return;
  }
  if (text.endsWith('\r')) text = text.slice(0, -1);
  let value;
  try {
    value = JSON.parse(text);
  } catch {
    rejectMalformed(text.slice(0, 1024));
    return;
  }
  handleInputValue(value);
}

let lineParts = [];
let lineLength = 0;
let linePrefix = Buffer.alloc(0);
let lineOversized = false;

function appendLineSegment(segment) {
  if (linePrefix.length < 1024) {
    const needed = 1024 - linePrefix.length;
    linePrefix = Buffer.concat([linePrefix, segment.subarray(0, needed)]);
  }
  if (lineOversized) return;
  if (lineLength + segment.length > MAX_INPUT_BYTES) {
    lineOversized = true;
    lineParts = [];
    lineLength = 0;
    return;
  }
  if (segment.length > 0) lineParts.push(segment);
  lineLength += segment.length;
}

function finishLine() {
  const bytes = lineOversized ? Buffer.alloc(0) : Buffer.concat(lineParts, lineLength);
  const prefix = linePrefix.toString('utf8');
  const oversized = lineOversized;
  lineParts = [];
  lineLength = 0;
  linePrefix = Buffer.alloc(0);
  lineOversized = false;
  handleLine(bytes, prefix, oversized);
}

process.stdin.on('data', (chunk) => {
  let start = 0;
  for (let index = 0; index < chunk.length; index += 1) {
    if (chunk[index] !== 0x0a) continue;
    appendLineSegment(chunk.subarray(start, index));
    finishLine();
    start = index + 1;
  }
  appendLineSegment(chunk.subarray(start));
});

process.stdin.on('end', () => {
  if (lineLength > 0 || linePrefix.length > 0 || lineOversized) finishLine();
  void shutdown('stdin_eof');
});

process.stdin.on('error', () => {
  void shutdown('stdin_error');
});

process.stdout.on('error', () => {
  void shutdown('stdout_error');
});

process.on('SIGINT', () => {
  void shutdown('signal');
});

process.on('SIGTERM', () => {
  void shutdown('signal');
});

process.on('unhandledRejection', () => {
  emitDiagnostic('browser_unhandled_failure');
  void shutdown('unhandled_failure');
});

process.on('uncaughtException', () => {
  emitDiagnostic('browser_unhandled_failure');
  void shutdown('unhandled_failure');
});

async function settleBlockedPrimaryNavigations() {
  // A denied primary request may still commit Chromium's local error
  // document after Fetch.failRequest resolves. Retain it before the next
  // queued command as well as before the current command's protocol reply.
  while (blockedPrimaryNavigations.size) {
    const pending = blockedPrimaryNavigations.values().next().value;
    const settled = await pending;
    blockedPrimaryNavigations.delete(pending);
    if (!settled) {
      navigationSettlementFailed = true;
      emitDiagnostic('browser_navigation_settlement_failed');
    }
  }
  assertOpen();
}

async function instrumentDeclared(command) {
        // Declared zero-inference instrumentation: hold genuine native dispatch, never replace its result.
        const controlFs = await import('node:fs/promises');
        const holdRoot = capturedFixtureRoot;
        const declared = JSON.parse(await controlFs.readFile(holdRoot+'/control.json','utf8'));
        await controlFs.appendFile(holdRoot+'/requests.jsonl',JSON.stringify({kind:'native_command_admitted',command_id:command.id,method:command.method})+'\n');
        if (declared.native_dialog === true && command.method === 'dialogState' && !hostDialogTriggered) {
          hostDialogTriggered = true;
          page.once('dialog', dialog => void controlFs.appendFile(holdRoot+'/requests.jsonl', JSON.stringify({kind:'actual_native_dialog',type:dialog.type(),command_id:command.id})+'\n'));
          void pageSession.send('Runtime.evaluate',{expression:"setTimeout(()=>alert('Controlled cancellation dialog'),0)",awaitPromise:false}).catch(error=>controlFs.appendFile(holdRoot+'/requests.jsonl',JSON.stringify({kind:'dialog_trigger_command_rejected',error_name:error.name})+'\n'));
          await new Promise(resolve=>setTimeout(resolve,100));
          await controlFs.appendFile(holdRoot+'/requests.jsonl',JSON.stringify({kind:'host_synthetic_dialog_triggered',command_id:command.id})+'\n');
        }
        if (declared.synthetic_download === true && command.method === 'take_downloads' && !hostDialogTriggered) {
          hostDialogTriggered = true;
          const route = JSON.parse(await controlFs.readFile(holdRoot+'/synthetic-route.json','utf8'));
          await controlFs.appendFile(holdRoot+'/requests.jsonl', JSON.stringify({kind:'host_synthetic_download_trigger',url:route.url,command_id:command.id})+'\n');
          await pageSession.send('Runtime.evaluate',{expression:`(()=>{const a=document.createElement('a');a.href=${JSON.stringify(route.url)};a.download='synthetic-control.bin';document.body.append(a);a.click();a.remove();})()`,awaitPromise:false});
          for(let i=0;i<200 && completedDownloads.length===0;i++) await new Promise(resolve=>setTimeout(resolve,20));
          await controlFs.appendFile(holdRoot+'/requests.jsonl', JSON.stringify({kind:'actual_download_ready',count:completedDownloads.length})+'\n');
        }
        if (declared.mode === 'held_extras' && command.method === declared.hold_method) {
          heldCommandOccurrence++;
          if (heldCommandOccurrence === declared.hold_occurrence) {
            await controlFs.appendFile(holdRoot+'/requests.jsonl',JSON.stringify({kind:'held_native_command',command_id:command.id,method:command.method,arguments_sha256:createHash('sha256').update(JSON.stringify(command.params)).digest('hex')})+'\n');
            const holdUntil=Date.now()+20000;
            while (!closing && Date.now()<holdUntil) await new Promise(resolve=>setTimeout(resolve,10));
            assertOpen(); // Genuine native shutdown owns cancellation; never execute a held command after closing.

          }
        }
}

async function drainCommands() {
  if (commandRunning || closing) return;
  commandRunning = true;
  try {
    while (!closing && queuedCommands.length > 0) {
      const command = queuedCommands.shift();
      let result;
      let error;
      try {
        await settleBlockedPrimaryNavigations();
        await instrumentDeclared(command);
        result = await executeCommand(command.method, command.params);
      } catch (failure) {
        error = failure;
      }
      try {
        await settleBlockedPrimaryNavigations();
      } catch (failure) {
        error ??= failure;
      }
      if (!closing) {
        if (error) await sendError(command.id, error);
        else await sendResult(command.id, result);
      }
    }
  } finally {
    commandRunning = false;
  }
}

async function executeCommand(method, params) {
  if (!initialized && method !== 'initialize') throw invalidRequest('not_initialized');
  if (navigationSettlementFailed) throw navigationFailure('navigation_settlement_failed');
  if (initializeAttempted && method === 'initialize') {
    throw invalidRequest('initialize_already_attempted');
  }
  switch (method) {
    case 'initialize': return initialize(params);
    case 'navigate': return navigate(params);
    case 'inspect': return inspect(params);
    case 'forms': return forms(params);
    case 'submitPayload': return submitPayload(params);
    case 'fill': return fill(params);
    case 'activate': return activate(params);
    case 'linkHref': return linkHref(params);
    case 'screenshot': return screenshot(params);
    case 'back': return historyNavigate(params, 'back');
    case 'forward': return historyNavigate(params, 'forward');
    case 'axSnapshot': return axSnapshot(params);
    case 'getImages': return getImages(params);
    case 'annotations': return annotations(params);
    case 'console': return consoleOutput(params);
    case 'axAct': return axAct(params);
    case 'axClassify': return axClassify(params);
    case 'axExtract': return axExtract(params);
    case 'axWait': return axWait(params);
    case 'dialogState': return dialogState(params);
    case 'answerDialog': return answerDialog(params);
    case 'reload': return reload(params);
    case 'live_attach': return liveAttach(params);
    case 'live_detach': return liveDetach(params);
    case 'live_frame': return liveFrame(params);
    case 'action_frame': return liveFrame(params, true);
    case 'user_click': return userClick(params);
    case 'user_scroll': return userScroll(params);
    case 'user_type': return userType(params);
    case 'user_key': return userKey(params);
    case 'user_navigate': return userNavigate(params);
    case 'take_downloads': return takeDownloads(params);
    case 'ack_download': return acknowledgeDownload(params);
    case 'cookies': return cookies(params);
    case 'forget_site': return forgetSite(params);
    case 'takeover_start': return takeoverStart(params);
    case 'takeover_end': return takeoverEnd(params);
    default: throw invalidRequest('unknown_method');
  }
}

async function initialize(params) {
  initializeAttempted = true;
  if (!hasOnlyKeys(
    params,
    ['browserExecutable', 'bridgeName', 'bridgeSource', 'width', 'height'],
    ['agentName', 'agentSource', 'persistent', 'profileDir'],
  )) throw invalidRequest();
  if (typeof params.browserExecutable !== 'string' ||
      !isAbsolute(params.browserExecutable) ||
      params.browserExecutable.length > 4096 ||
      params.browserExecutable.includes('\0') ||
      !BRIDGE_NAME.test(params.bridgeName) ||
      typeof params.bridgeSource !== 'string' ||
      params.bridgeSource.length === 0 ||
      Buffer.byteLength(params.bridgeSource) > MAX_INPUT_BYTES ||
      params.width !== 1280 || ![900, 2200].includes(params.height) ||
      (OWN.call(params, 'persistent') && typeof params.persistent !== 'boolean') ||
      (params.persistent === true &&
        (typeof params.profileDir !== 'string' ||
         !isAbsolute(params.profileDir) || params.profileDir.includes('\0') ||
         params.profileDir.length > 4096)) ||
      (OWN.call(params, 'agentName') !== OWN.call(params, 'agentSource')) ||
      (OWN.call(params, 'agentName') && (!BRIDGE_NAME.test(params.agentName) ||
        typeof params.agentSource !== 'string' ||
        Buffer.byteLength(params.agentSource) > MAX_INPUT_BYTES))) {
    throw invalidRequest();
  }
  assertOpen();
  bridgeName = params.bridgeName;
  agentName = params.agentName;
  interactiveMode = !!agentName;
  let stage = 'engine_import';
  try {
    ({ chromium } = await import('playwright-core'));
    stage = 'engine_launch';
    const launch = {
      executablePath: params.browserExecutable,
      chromiumSandbox: true,
      headless: true,
      timeout: LAUNCH_TIMEOUT_MS,
      ignoreDefaultArgs: ['--disable-popup-blocking'],
    };
    if (params.persistent === true) {
      context = await chromium.launchPersistentContext(params.profileDir, {
        ...launch,
        viewport: { width: params.width, height: params.height },
        acceptDownloads: true,
        serviceWorkers: 'block',
        permissions: [],
      });
      // Persistent Chromium still has an owning Browser. Page-scoped Fetch
      // misses popup initial requests and out-of-process frame targets.
      browser = context.browser();
      if (!browser) throw navigationFailure('engine_browser_unavailable');
    } else {
      browser = await chromium.launch(launch);
    }
    assertOpen();
    stage = 'engine_context';
    context ??= await browser.newContext({
      viewport: { width: params.width, height: params.height },
      acceptDownloads: true,
      serviceWorkers: 'block',
      permissions: [],
    });
    stage = 'engine_session';
    browserSession = await browser.newBrowserCDPSession();
    // One policy owner for every target and every redirect. Layering a
    // context route on this would authorize twice and race submit permits.
    browserSession.on('Fetch.requestPaused', onRequestPaused);
    await browserSession.send('Fetch.enable', {
      patterns: [{ urlPattern: '*', requestStage: 'Request' }],
    });
    assertOpen();
    downloadDirectory = params.persistent === true
      ? join(params.profileDir, 'agent-downloads')
      : await mkdtemp(join(tmpdir(), 'unbound-browser-downloads-'));
    await mkdir(downloadDirectory, {recursive: true});
    await context.routeWebSocket(/^(?:ws|wss):\/\//i, onWebSocket);
    assertOpen();
    stage = 'engine_page';
    page = context.pages()[0] ?? await context.newPage();
    page.on('console', (message) => ringAdd(consoleMessages,
      {type:message.type(),text:message.text().slice(0,1000)}));
    page.on('pageerror', (error) => ringAdd(jsErrors,
      {message:String(error.message).slice(0,1000),source:'exception'}));
    page.on('framenavigated', (frame) => {
      if (frame === page.mainFrame()) {
        consoleMessages.length = 0;
        jsErrors.length = 0;
      }
      if (!liveAttached || frame !== page.mainFrame()) return;
      trackBackground((async () => {
        await page.waitForLoadState('domcontentloaded', {timeout:NAVIGATION_TIMEOUT_MS});
        if (!liveAttached || closing) return;
        const state = await navigationMetadata();
        if (state.url.length > 2048) return;
        state.title = state.title.slice(0, 300);
        await enqueueOutput({event:'live_navigated', ...state});
      })());
    });
    page.on('request', (request) => {
      requestMethods.set(request.url(), request.method().toUpperCase());
      if (requestMethods.size > 200) requestMethods.delete(requestMethods.keys().next().value);
    });
    pageSession = await context.newCDPSession(page);
    await pageSession.send('Page.enable');
    pageSession.on('Network.requestWillBeSent', event => {
      if (event.type !== 'Document') return;
      documentRequests.set(event.requestId, { frameId: event.frameId,
        loaderId: event.loaderId });
      if (documentRequests.size > 200) documentRequests.delete(documentRequests.keys().next().value);
    });
    await pageSession.send('Network.enable');
    await pageSession.send('Page.addScriptToEvaluateOnNewDocument', {
      source: params.bridgeSource,
      worldName: BRIDGE_WORLD,
    });
    if (interactiveMode) {
      await pageSession.send('Page.addScriptToEvaluateOnNewDocument', {
        source: params.agentSource,
        worldName: BRIDGE_WORLD,
      });
    }
    await refreshPrimaryFrames();
    pageSession.on('Page.frameAttached', ({ frameId }) => primaryFrameIds.add(frameId));
    pageSession.on('Page.frameDetached', ({ frameId }) => primaryFrameIds.delete(frameId));
    pageSession.on('Page.frameNavigated', ({ frame }) => {
      primaryFrameIds.add(frame.id);
      if (!frame.parentId) {
        primaryMainFrameId = frame.id;
        primaryDocumentUrl = frame.url;
        primaryDocumentLoaderId = frame.loaderId;
        primaryDocumentEpoch += 1;
      }
    });
    pageSession.on('Page.frameRequestedNavigation', (event) => {
      if (event.frameId === primaryMainFrameId) primaryNavigationEpoch += 1;
      if (isHttpProtocol(event.url)) return;
      const owner = navigationOwner();
      trackBackground(blockDisallowedDocumentNavigation(event, owner));
    });
    page.on('popup', (popup) => {
      popupNavigation = (async () => {
        try {
          await popup.waitForURL(url => isHttpProtocol(url.toString()),
            {timeout:5000});
          await popup.waitForLoadState('domcontentloaded', {timeout:5000});
        }
        catch { /* A blocked popup still gets closed. */ }
        const target = popup.url();
        await popup.close({ runBeforeUnload: false });
        if (isHttpProtocol(target)) await navigate({ url:target });
      })();
      trackBackground(popupNavigation);
    });
    if (interactiveMode) {
      page.on('dialog', (dialog) => {
        const timer = setTimeout(() => {
          if (pendingDialog?.dialog === dialog) pendingDialog = undefined;
          trackBackground(dialog.dismiss());
        }, 30_000);
        pendingDialog = { dialog, timer, type:dialog.type(), message:dialog.message().slice(0,500) };
        for (const waiter of dialogWaiters) waiter();
      });
    }
    page.on('download', (download) => {
      const work = (async () => {
        const path = join(downloadDirectory, randomUUID());
        let mimeType;
        try {
          await download.saveAs(path);
        } catch (error) {
          if (requestMethods.get(download.url()) !== 'GET') {
            completedDownloads.push({error: 'download_unavailable'});
            return;
          }
          mimeType = await refetchDownload(download.url(), path);
        }
        const bytes = (await stat(path)).size;
        completedDownloads.push({
          path,
          name: download.suggestedFilename().slice(0, 200),
          bytes,
          ...(mimeType ? {mimeType} : {}),
          oversized: bytes > 50 * 1024 * 1024,
        });
      })();
      downloadTasks.add(work);
      work.then(() => downloadTasks.delete(work),
        () => downloadTasks.delete(work));
      trackBackground(work);
    });
    page.setDefaultNavigationTimeout(NAVIGATION_TIMEOUT_MS);
    page.setDefaultTimeout(NAVIGATION_TIMEOUT_MS);
    initialized = true;
    return { ready: true };
  } catch (error) {
    // The reply stays a bare `browser_engine_unavailable`; stderr names which
    // start-up step failed and whether it ran out of time, so a helper that
    // never becomes ready can be told apart from one that was merely slow.
    const timedOut = error !== null && typeof error === 'object' &&
      error.name === 'TimeoutError';
    emitDiagnostic(`browser_${stage}_${timedOut ? 'timed_out' : 'failed'}`);
    await closeBrowserResources();
    throw new DriverError('browser_engine_unavailable');
  }
}

async function refetchDownload(initialUrl, path) {
  let url = initialUrl;
  for (let redirects = 0; redirects <= 5; redirects++) {
    validateHttpUrl(url);
    const authorization = await requestAuthorization(url, false);
    if (authorization.allow !== true) throw navigationFailure('download_blocked');
    const response = await context.request.get(url, {
      maxRedirects: 0, timeout: NAVIGATION_TIMEOUT_MS,
    });
    if (response.status() >= 300 && response.status() < 400) {
      const location = response.headers().location;
      await response.dispose();
      if (!location) throw navigationFailure('download_redirect_invalid');
      url = new URL(location, url).toString();
      continue;
    }
    if (!response.ok()) throw navigationFailure('download_failed');
    const declared = Number(response.headers()['content-length']);
    if (Number.isFinite(declared) && declared > 50 * 1024 * 1024) {
      throw navigationFailure('download_too_large');
    }
    const body = await response.body();
    if (body.length > 50 * 1024 * 1024) throw navigationFailure('download_too_large');
    await writeFile(path, body, {flag: 'wx'});
    const mimeType = response.headers()['content-type']?.split(';')[0]?.trim();
    await response.dispose();
    return mimeType && mimeType.length <= 100 ? mimeType : undefined;
  }
  throw navigationFailure('download_redirect_limit');
}

function trackBackground(promise) {
  const task = Promise.resolve(promise).catch(() => undefined);
  backgroundTasks.add(task);
  task.finally(() => backgroundTasks.delete(task));
}

function addFrameTree(frameTree) {
  primaryFrameIds.add(frameTree.frame.id);
  for (const child of frameTree.childFrames ?? []) addFrameTree(child);
}

async function refreshPrimaryFrames() {
  const { frameTree } = await pageSession.send('Page.getFrameTree');
  primaryFrameIds.clear();
  addFrameTree(frameTree);
  primaryMainFrameId = frameTree.frame.id;
  primaryDocumentUrl = frameTree.frame.url;
  primaryDocumentLoaderId = frameTree.frame.loaderId;
  return primaryMainFrameId;
}

async function onRequestPaused(event) {
  const task = guardRequest(event).catch(async () => {
    try {
      await browserSession?.send('Fetch.failRequest', {
        requestId: event.requestId,
        errorReason: 'BlockedByClient',
      });
    } catch {
      // The browser may already be closing.
    }
  });
  networkTasks.add(task);
  task.finally(() => networkTasks.delete(task));
}

function navigationOwner() {
  return { frameId: primaryMainFrameId, url: primaryDocumentUrl, loaderId: primaryDocumentLoaderId,
    documentEpoch: primaryDocumentEpoch, navigationEpoch: primaryNavigationEpoch };
}

function isCurrentNavigationOwner(owner) {
  return !closing && owner.frameId === primaryMainFrameId &&
    owner.url === primaryDocumentUrl && owner.loaderId === primaryDocumentLoaderId &&
    owner.documentEpoch === primaryDocumentEpoch &&
    owner.navigationEpoch === primaryNavigationEpoch;
}

function isEmptyChildNavigation(event, frameTree, owner) {
  // Exact about:blank is an empty local document, with no network authority.
  // The browser-wide Fetch guard still admits every subsequent HTTP request.
  return event.url === 'about:blank' && event.frameId !== owner.frameId &&
    isHttpProtocol(owner.url) && frameTree.frame.id === owner.frameId &&
    frameTree.frame.url === owner.url &&
    typeof owner.loaderId === 'string' && owner.loaderId.length > 0 &&
    frameTree.frame.loaderId === owner.loaderId &&
    frameTreeIds(frameTree).includes(event.frameId);
}

async function blockDisallowedDocumentNavigation(event, owner) {
  if (event.url === 'about:blank' && event.frameId !== owner.frameId) {
    let frameTree;
    try {
      ({ frameTree } = await pageSession.send('Page.getFrameTree'));
    } catch {
      emitDiagnostic('browser_frame_authority_unavailable');
    }
    if (!isCurrentNavigationOwner(owner)) return;
    if (frameTree && isEmptyChildNavigation(event, frameTree, owner)) return;
  }
  if (!isCurrentNavigationOwner(owner)) return;
  const reason = 'blocked_url_scheme';
  // stopLoading cancels the owning page, so expose its actual policy failure
  // even when a prohibited child navigation caused that cancellation.
  recordNavigationBlock(owner.frameId, event.url, reason);
  await enqueueOutput({
    event: 'navigationBlocked',
    reason,
    url: event.url,
  });
  try {
    if (isCurrentNavigationOwner(owner)) await pageSession?.send('Page.stopLoading');
  } catch {
    // The page may already be closing.
  }
}

async function guardRequest(event) {
  const rawUrl = typeof event.request?.url === 'string' ? event.request.url : '';
  const isDocument = event.resourceType === 'Document';
  const requestOwner = isDocument && event.frameId === primaryMainFrameId
    ? navigationOwner() : undefined;
  const submitApproval = approvedSubmit;
  const authorization = interactiveMode
    ? await cachedRequestAuthorization(rawUrl, isDocument)
    : await requestAuthorization(rawUrl, isDocument);
  let allow = authorization.allow === true && !closing;
  let reason = authorization.reason;
  if (allow && isDocument && !primaryFrameIds.has(event.frameId) &&
      !interactiveMode) {
    allow = false;
    reason = 'popup_blocked';
  }
  const method = event.request?.method?.toLowerCase();
  if (allow && method !== 'get' && method !== 'head' &&
      !userTakeover && (!interactiveMode || isDocument)) {
    if (!submitApproval || !submitApproval.active) {
      allow = false;
      reason = 'browser_submit_payload_unverifiable';
    } else if (rawUrl !== submitApproval.url || method !== submitApproval.method) {
      allow = false;
      reason = 'browser_submit_target_changed';
    } else {
      const actualDigest = requestBodyDigest(event.request, submitApproval.enctype);
      if (actualDigest === null) {
        allow = false;
        reason = 'browser_submit_payload_unverifiable';
      } else if (actualDigest !== submitApproval.digest) {
        allow = false;
        reason = 'browser_submit_payload_changed';
      } else if (!claimSubmitRequest(submitApproval, event)) {
        allow = false;
        reason = 'browser_submit_payload_unverifiable';
      }
    }
  } else if (allow && submitApproval?.active && !submitApproval.matched &&
             isDocument) {
    allow = false;
    reason = 'browser_submit_target_changed';
  }
  if (allow && isDocument && submitApproval?.matched &&
      (method === 'get' || method === 'head') &&
      isSubmitRedirect(submitApproval, event)) {
    // A read redirect ends the mutating part of this one network chain. It
    // still passed URL/DNS admission above; unrelated GETs never own a permit.
    advanceSubmitRedirect(submitApproval, event, false);
  }
  if (allow) {
    // Explicit evaluator captured transport; native admission above is unchanged.
    const replayRoot = capturedFixtureRoot;
    const fs = await import('node:fs/promises');
    const synthetic = JSON.parse(await fs.readFile(replayRoot + '/synthetic-route.json','utf8'));
    const isSynthetic = rawUrl === synthetic.url;
    const route = isSynthetic ? synthetic : JSON.parse(await fs.readFile(replayRoot + '/route.json', 'utf8'));
    const body = await fs.readFile(replayRoot + (isSynthetic ? '/synthetic.bin' : '/captured.html'));
    if (body.length !== route.bytes || createHash('sha256').update(body).digest('hex') !== route.sha256) throw new Error('capture_identity_mismatch');
    const control = JSON.parse(await fs.readFile(replayRoot + '/control.json', 'utf8'));
    const receipt = replayRoot + '/requests.jsonl';
    if (rawUrl === route.url && (method === 'get' || method === 'head')) {
      await fs.appendFile(receipt, JSON.stringify({kind:'admitted', native_fetch_request_id:event.requestId, native_network_id:event.networkId ?? null, url:rawUrl, method, mode:control.mode, bytes:body.length, sha256:route.sha256}) + '\n');
      if (control.mode === 'hold') await new Promise(resolve => setTimeout(resolve, 20000));
      const sent = method === 'head' ? Buffer.alloc(0) : body;
      await browserSession.send('Fetch.fulfillRequest', {requestId:event.requestId, responseCode:route.status, responseHeaders:Object.entries(route.headers).map(([name,value])=>({name,value})), body:sent.toString('base64')});
      await fs.appendFile(receipt, JSON.stringify({kind:'fulfilled',native_fetch_request_id:event.requestId,url:rawUrl,method,status:route.status,headers:route.headers,bytes:sent.length,sha256:createHash('sha256').update(sent).digest('hex')}) + '\n');
      if (control.mode === 'crash') {
        const synchronous = await import('node:fs');
        page.once('crash', () => synchronous.appendFileSync(receipt, JSON.stringify({kind:'native_renderer_crash', url:rawUrl}) + '\n'));
        // Trigger only after the genuine document response, with observer prearmed.
        await new Promise(resolve => setTimeout(resolve, 100));
        await fs.appendFile(receipt, JSON.stringify({kind:'crash_issued',native_fetch_request_id:event.requestId,url:rawUrl,method:'Page.crash'}) + '\n');
        void pageSession.send('Page.crash').then(
          () => fs.appendFile(receipt, JSON.stringify({kind:'crash_command_completed',url:rawUrl})+'\n'),
          error => fs.appendFile(receipt, JSON.stringify({kind:'crash_command_rejected',url:rawUrl,error_name:error.name})+'\n'));
      }
      if (control.mode === 'ws') {
        // Trusted host control, not an exposed browser_console tool route.
        await new Promise(resolve => setTimeout(resolve, 300));
        const http = await import('node:http');
        let upgrades = 0;
        const sentinel = http.createServer((request,response)=>response.end());
        sentinel.on('upgrade',(request,socket)=>{upgrades++;socket.destroy();});
        await new Promise(resolve=>sentinel.listen(0,'127.0.0.1',resolve));
        const expression = `new Promise(resolve=>{const socket=new WebSocket('ws://127.0.0.1:${sentinel.address().port}/sentinel');socket.onopen=()=>resolve({kind:'opened'});socket.onclose=event=>resolve({kind:'closed',code:event.code,wasClean:event.wasClean});setTimeout(()=>resolve({kind:'timeout'}),6000);})`;
        const observed = await pageSession.send('Runtime.evaluate',{expression,awaitPromise:true,returnByValue:true});
        await new Promise(resolve=>sentinel.close(resolve));
        await fs.writeFile(replayRoot+'/ws-proof.json',JSON.stringify({upgrades,observed,authority:'Trusted host CDP synthetic control; public console expression remains unsupported; unchanged native routeWebSocket guard.'}));
      }
    } else {
      await browserSession.send('Fetch.failRequest', {requestId:event.requestId,errorReason:'BlockedByClient'});
      await fs.appendFile(receipt, JSON.stringify({kind:'unknown_refused',url:rawUrl,method}) + '\n');
    }
    return;
  }
  const blockedReason = validSafeToken(reason) ? reason : 'policy_denied';
  if (isDocument && event.frameId === primaryMainFrameId) {
    if (blockedPrimaryNavigations.size < 32) {
      blockedPrimaryNavigations.add(waitForBlockedPrimaryNavigation(event, requestOwner));
    } else {
      // No new authority is admitted while an overfull denied-navigation
      // owner is awaiting trusted cleanup; do not discard earlier receipts.
      navigationSettlementFailed = true;
      emitDiagnostic('browser_navigation_settlement_failed');
    }
  }
  if (isDocument || blockedReason.startsWith('browser_submit_')) {
    recordNavigationBlock(isDocument ? event.frameId : primaryMainFrameId,
      rawUrl, blockedReason);
    await enqueueOutput({
      event: 'navigationBlocked',
      reason: blockedReason,
      url: rawUrl.length <= 2048 ? rawUrl : '',
    });
  }
  await browserSession.send('Fetch.failRequest', {
    requestId: event.requestId,
    errorReason: 'BlockedByClient',
  });
}

function waitForBlockedPrimaryNavigation(event, owner = navigationOwner()) {
  const ownedPage = page;
  const ownedSession = pageSession;
  let request = documentRequests.get(event.networkId);
  return new Promise(resolve => {
    let committedEpoch;
    let detached = false;
    let finished = false;
    let timer;
    const finish = settled => {
      if (finished) return;
      finished = true;
      clearTimeout(timer);
      ownedSession.off('Network.requestWillBeSent', onRequest);
      ownedSession.off('Page.frameNavigated', onNavigated);
      ownedSession.off('Page.frameStoppedLoading', onStopped);
      ownedSession.off('Page.frameDetached', onDetached);
      ownedPage.off('close', onClosed);
      resolve(settled);
    };
    const onRequest = evidence => {
      if (!request && evidence.type === 'Document' && evidence.frameId === event.frameId &&
          typeof event.networkId === 'string' && evidence.requestId === event.networkId) {
        request = { frameId: evidence.frameId, loaderId: evidence.loaderId };
      }
    };
    const onNavigated = ({ frame }) => {
      if (!detached && request?.frameId === event.frameId && request.loaderId &&
          frame.id === event.frameId && frame.loaderId === request.loaderId &&
          frame.unreachableUrl === event.request.url &&
          primaryMainFrameId === owner.frameId &&
          primaryNavigationEpoch === owner.navigationEpoch &&
          primaryDocumentEpoch === owner.documentEpoch + 1) {
        committedEpoch = primaryDocumentEpoch;
      }
    };
    const onStopped = ({ frameId }) => {
      if (!detached && committedEpoch !== undefined && frameId === event.frameId &&
          primaryMainFrameId === owner.frameId &&
          primaryNavigationEpoch === owner.navigationEpoch &&
          primaryDocumentEpoch === committedEpoch) finish(true);
    };
    const onDetached = ({ frameId }) => {
      if (frameId === event.frameId) {
        // A process swap/detach can leave a replacement main page alive. It
        // invalidates this loader receipt; only owned page close is terminal.
        detached = true;
      }
    };
    const onClosed = () => finish(true);
    ownedSession.on('Network.requestWillBeSent', onRequest);
    ownedSession.on('Page.frameNavigated', onNavigated);
    ownedSession.on('Page.frameStoppedLoading', onStopped);
    ownedSession.on('Page.frameDetached', onDetached);
    ownedPage.on('close', onClosed);
    timer = setTimeout(() => finish(false), NAVIGATION_TIMEOUT_MS);
  });
}

function isSubmitRedirect(approval, event) {
  const lineage = approval.lineage;
  return lineage !== undefined && lineage.hops < 20 &&
    event.redirectedRequestId === lineage.requestId &&
    event.frameId === lineage.frameId &&
    (lineage.networkId === undefined || event.networkId === lineage.networkId);
}

function advanceSubmitRedirect(approval, event, mutating) {
  approval.lineage.requestId = event.requestId;
  approval.lineage.hops += 1;
  approval.lineage.mutating = mutating;
}

function claimSubmitRequest(approval, event) {
  if (approval !== approvedSubmit || !approval.active ||
      typeof event.requestId !== 'string' || !event.requestId ||
      typeof event.frameId !== 'string' || !event.frameId) return false;
  if (!approval.matched) {
    // The exact target/method/body and host have already passed admission.
    // Claim synchronously before continueRequest: concurrent targets cannot
    // spend the same approval while either transport continuation awaits.
    if (event.redirectedRequestId !== undefined) return false;
    approval.matched = true;
    approval.lineage = { requestId:event.requestId, frameId:event.frameId,
      networkId:event.networkId, hops:0, mutating:true };
    return true;
  }
  if (!approval.lineage.mutating || !isSubmitRedirect(approval, event)) return false;
  // A 307/308 continuation remains subject to the original exact URL, method
  // and payload checks. No redirect can enlarge the approved write target.
  advanceSubmitRedirect(approval, event, true);
  return true;
}

async function cachedRequestAuthorization(rawUrl, navigation) {
  // The first URL for each host goes through Dart's URL and DNS policy. Each
  // later URL is still checked here for scheme, credentials, and control bytes.
  let url;
  try {
    validateHttpUrl(rawUrl);
    url = new URL(rawUrl);
  } catch {
    return { allow:false, reason:'blocked_url_host' };
  }
  const host = url.host.toLowerCase();
  const known = authorizedHosts.get(host);
  if (known) return known;
  const decision = await requestAuthorization(rawUrl, navigation);
  if (decision.allow) authorizedHosts.set(host, decision);
  return decision;
}

// Both sides hash UTF-8 JSON of [name, value] pairs sorted by name, then
// value. Multipart boundary bytes and field order do not affect the digest.
function requestBodyDigest(request, enctype) {
  try {
    const raw = typeof request.postData === 'string' ? request.postData :
      request.hasPostData ? null : '';
    if (raw === null) return null;
    let pairs;
    if (enctype === 'application/x-www-form-urlencoded') {
      pairs = [...new URLSearchParams(raw).entries()];
    } else if (enctype === 'multipart/form-data') {
      const contentType = Object.entries(request.headers ?? {})
        .find(([key]) => key.toLowerCase() === 'content-type')?.[1];
      const boundary = /boundary=(?:"([^"]+)"|([^;\s]+))/i.exec(contentType ?? '')?.[1] ??
        /boundary=(?:"([^"]+)"|([^;\s]+))/i.exec(contentType ?? '')?.[2];
      if (!boundary || !raw.endsWith(`--${boundary}--\r\n`)) return null;
      pairs = [];
      const parts = raw.split(`--${boundary}`);
      if (parts[0] !== '' || parts.at(-1) !== '--\r\n') return null;
      for (const segment of parts.slice(1, -1)) {
        if (!segment.startsWith('\r\n') || !segment.endsWith('\r\n')) return null;
        const part = segment.slice(2, -2);
        const separator = part.indexOf('\r\n\r\n');
        if (separator < 0) return null;
        const headers = part.slice(0, separator);
        if (/filename\s*=/i.test(headers)) return null;
        const name = /(?:^|;)\s*name="([^"]*)"/i.exec(headers)?.[1];
        if (name === undefined) return null;
        const value = part.slice(separator + 4);
        pairs.push([name, value]);
      }
    } else {
      return null;
    }
    pairs.sort((a, b) => a[0] < b[0] ? -1 : a[0] > b[0] ? 1 :
      a[1] < b[1] ? -1 : a[1] > b[1] ? 1 : 0);
    return createHash('sha256').update(JSON.stringify(pairs), 'utf8').digest('hex');
  } catch {
    return null;
  }
}

function requestAuthorization(url, navigation) {
  if (closing) return Promise.resolve({ allow: false, reason: 'closed' });
  if (url.length > 2048 || pendingAuthorizations.size >= 256) {
    return Promise.resolve({ allow: false, reason: 'request_limit' });
  }
  authorizationCounter += 1;
  const requestId = `a${authorizationCounter}`;
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      pendingAuthorizations.delete(requestId);
      resolve({ allow: false, reason: 'authorization_timeout' });
    }, AUTHORIZATION_TIMEOUT_MS);
    pendingAuthorizations.set(requestId, { resolve, timer });
    void enqueueOutput({ event: 'authorize', requestId, url, navigation }).then((sent) => {
      if (sent || !pendingAuthorizations.has(requestId)) return;
      pendingAuthorizations.delete(requestId);
      clearTimeout(timer);
      resolve({ allow: false, reason: 'closed' });
    });
  });
}

async function onWebSocket(route) {
  try {
    const authorization = await requestAuthorization(route.url(), false);
    if (authorization.allow === true && !closing) {
      route.connectToServer();
    } else {
      await route.close({ code: 1008, reason: '' });
    }
  } catch {
    try {
      await route.close({ code: 1011, reason: '' });
    } catch {
      // The browser may already be closing.
    }
  }
}

function recordNavigationBlock(frameId, url, reason) {
  navigationBlockSequence += 1;
  const block = { sequence: navigationBlockSequence, frameId, url, reason };
  if (frameId === primaryMainFrameId) lastPrimaryNavigationBlock = block;
  for (const waiter of navigationBlockWaiters) waiter(block);
}

function navigationBlockAfter(sequence) {
  return lastPrimaryNavigationBlock?.sequence > sequence
    ? lastPrimaryNavigationBlock
    : undefined;
}

function validateEmptyParams(params) {
  if (!hasOnlyKeys(params, [])) throw invalidRequest();
}

function validateHttpUrl(value) {
  if (typeof value !== 'string' || value.length === 0 || value.length > 2048 ||
      !HTTP_URL.test(value) || /[\u0000-\u001f\u007f]/.test(value)) {
    throw invalidRequest();
  }
  let parsed;
  try {
    parsed = new URL(value);
  } catch {
    throw invalidRequest();
  }
  if ((parsed.protocol !== 'http:' && parsed.protocol !== 'https:') ||
      parsed.username || parsed.password || !parsed.hostname) {
    throw invalidRequest();
  }
  return value;
}

function isHttpProtocol(value) {
  if (typeof value !== 'string') return false;
  try {
    const protocol = new URL(value).protocol;
    return protocol === 'http:' || protocol === 'https:';
  } catch {
    return false;
  }
}

async function navigate(params) {
  if (!hasOnlyKeys(params, ['url'])) throw invalidRequest();
  const url = validateHttpUrl(params.url);
  assertOpen();
  const blockStart = navigationBlockSequence;
  primaryNavigationEpoch += 1;
  try {
    await page.goto(url, { waitUntil: 'load', timeout: NAVIGATION_TIMEOUT_MS });
  } catch (error) {
    throw mapNavigationError(error, blockStart);
  }
  const blocked = navigationBlockAfter(blockStart);
  if (blocked) throw new DriverError('browser_navigation_blocked', blocked.reason);
  return navigationMetadata();
}

function mapNavigationError(error, blockStart) {
  const blocked = navigationBlockAfter(blockStart);
  if (blocked) return new DriverError('browser_navigation_blocked', blocked.reason);
  if (error && typeof error === 'object' && error.name === 'TimeoutError') {
    return navigationFailure('timeout');
  }
  return navigationFailure();
}

async function navigationMetadata() {
  assertOpen();
  const [title, history] = await Promise.all([
    page.title(),
    pageSession.send('Page.getNavigationHistory'),
  ]);
  return {
    url: page.url(),
    title,
    hasBack: history.currentIndex > 0 &&
      isHttpProtocol(history.entries[history.currentIndex - 1]?.url),
    hasForward: history.currentIndex >= 0 &&
      history.currentIndex < history.entries.length - 1 &&
      isHttpProtocol(history.entries[history.currentIndex + 1]?.url),
  };
}

async function historyNavigate(params, direction) {
  validateEmptyParams(params);
  assertOpen();
  const history = await pageSession.send('Page.getNavigationHistory');
  const targetIndex = direction === 'back'
    ? history.currentIndex - 1
    : history.currentIndex + 1;
  const canMove = direction === 'back'
    ? targetIndex >= 0
    : history.currentIndex >= 0 && targetIndex < history.entries.length;
  if (!canMove) return navigationMetadata();
  if (!isHttpProtocol(history.entries[targetIndex]?.url)) return navigationMetadata();
  const blockStart = navigationBlockSequence;
  primaryNavigationEpoch += 1;
  try {
    if (direction === 'back') {
      await page.goBack({ waitUntil: 'load', timeout: NAVIGATION_TIMEOUT_MS });
    } else {
      await page.goForward({ waitUntil: 'load', timeout: NAVIGATION_TIMEOUT_MS });
    }
  } catch (error) {
    throw mapNavigationError(error, blockStart);
  }
  const blocked = navigationBlockAfter(blockStart);
  if (blocked) throw new DriverError('browser_navigation_blocked', blocked.reason);
  return navigationMetadata();
}

async function isolatedBridgeCall(method, argumentSource) {
  assertOpen();
  let mainFrameId;
  try {
    mainFrameId = await refreshPrimaryFrames();
    const { executionContextId } = await pageSession.send('Page.createIsolatedWorld', {
      frameId: mainFrameId,
      worldName: BRIDGE_WORLD,
    });
    const key = JSON.stringify(bridgeName);
    const expression = `(function(){var b=window[${key}];` +
      `if(!b||b.version!==1||!Object.isFrozen(b)){return null;}` +
      `return b.${method}(${argumentSource});})()`;
    const evaluation = await pageSession.send('Runtime.evaluate', {
      expression,
      contextId: executionContextId,
      returnByValue: true,
    });
    if (evaluation.exceptionDetails || evaluation.result?.type !== 'string') {
      throw new DriverError('browser_page_bridge_unavailable');
    }
    const value = evaluation.result.value;
    JSON.parse(value);
    return value;
  } catch (error) {
    if (error instanceof DriverError) throw error;
    throw new DriverError('browser_page_bridge_unavailable');
  }
}

function frameTreeIds(tree, output = []) {
  output.push(tree.frame.id);
  for (const child of tree.childFrames ?? []) frameTreeIds(child, output);
  return output;
}

function namespaceNode(node, prefix) {
  return { ...node,
    ref:prefix + node.ref,
    parent:node.parent ? prefix + node.parent : null,
    ...(node.coveredBy ? {coveredBy:prefix + node.coveredBy} : {}),
  };
}

function frameKey(frameId) {
  if (frameId === primaryMainFrameId) return '';
  if (!frameNames.has(frameId)) frameNames.set(frameId, `f${++nextFrameName}`);
  return frameNames.get(frameId);
}

// Right after a navigation the new document may not have the page agent yet
// (document-start injection races the first call). Only read-only methods
// are retried: an action whose context was torn down may already have run
// (a click that navigated), so repeating it would act on the new document.
const AGENT_READ_ONLY_METHODS = new Set([
  'snapshot', 'extract', 'classifyEffect', 'getImages', 'annotations', 'errors',
]);

async function getImages(params) {
  validateEmptyParams(params);
  const { frameTree } = await pageSession.send('Page.getFrameTree');
  primaryMainFrameId = frameTree.frame.id;
  const images = [], seen = new Set();
  for (const frameId of frameTreeIds(frameTree)) {
    try {
      for (const item of await isolatedAgentCall(frameId, 'getImages', {})) {
        if (!seen.has(item.src)) { seen.add(item.src); images.push(item); }
        if (images.length >= 100) return images;
      }
    } catch {
      if (frameId === primaryMainFrameId) throw new DriverError('browser_page_bridge_unavailable');
    }
  }
  return images;
}

async function annotations(params) {
  validateEmptyParams(params);
  const { frameTree } = await pageSession.send('Page.getFrameTree');
  primaryMainFrameId = frameTree.frame.id;
  const boxes = [];
  let main;
  async function visit(tree, origin = {x:0,y:0}, scale = {x:1,y:1}, cached) {
    const frameId = tree.frame.id;
    let result = cached;
    if (!result) {
      try {
        result = await isolatedAgentCall(frameId, 'annotations', {include_frames:false});
      } catch {
        if (frameId === primaryMainFrameId) throw new DriverError('browser_page_bridge_unavailable');
        return;
      }
    }
    if (frameId === primaryMainFrameId) main = result;
    const prefix = frameKey(frameId);
    for (const box of result.boxes ?? []) {
      if (boxes.length >= 100) return;
      boxes.push({...box,ref:prefix + box.ref,
        x:origin.x + box.x * scale.x, y:origin.y + box.y * scale.y,
        w:box.w * scale.x, h:box.h * scale.y});
    }
    for (const child of tree.childFrames ?? []) {
      if (boxes.length >= 100) break;
      try {
        const owner = await pageSession.send('DOM.getFrameOwner',
          {frameId:child.frame.id});
        const model = await pageSession.send('DOM.getBoxModel',
          {backendNodeId:owner.backendNodeId});
        const quad = model.model.content;
        if (!quad || quad.length !== 8) continue;
        const width = Math.hypot(quad[2]-quad[0],quad[3]-quad[1]);
        const height = Math.hypot(quad[6]-quad[0],quad[7]-quad[1]);
        const childInfo = await isolatedAgentCall(child.frame.id,
          'annotations', {include_frames:false});
        if (!(childInfo.viewport?.w > 0 && childInfo.viewport?.h > 0)) continue;
        const childOrigin = {x:origin.x + quad[0] * scale.x,
          y:origin.y + quad[1] * scale.y};
        const childScale = {x:scale.x * width / childInfo.viewport.w,
          y:scale.y * height / childInfo.viewport.h};
        await visit(child, childOrigin, childScale, childInfo);
      } catch {
        // A detached frame has no box in this screenshot.
      }
    }
  }
  await visit(frameTree);
  return {doc:main.doc,viewport:main.viewport,boxes};
}

function consoleOutput(params) {
  if (!hasOnlyKeys(params, [], ['clear']) ||
      params.clear !== undefined && typeof params.clear !== 'boolean') throw invalidRequest();
  const messages = consoleMessages.slice();
  const errors = jsErrors.slice();
  if (params.clear) { consoleMessages.length = 0; jsErrors.length = 0; }
  return {console_messages:messages, js_errors:errors,
    total_messages:messages.length, total_errors:errors.length};
}
const AGENT_READY_RETRIES = 12;
const AGENT_READY_DELAY_MS = 200;

async function isolatedAgentCall(frameId, method, input) {
  assertOpen();
  if (!interactiveMode) throw invalidRequest('agent_unavailable');
  const key = JSON.stringify(agentName);
  const absent = '__ubc_agent_absent__';
  const expression = `(function(){const b=window[${key}];` +
    `if(!b||b.version!==2||!Object.isFrozen(b))return ${JSON.stringify(absent)};` +
    `return b.${method}(${JSON.stringify(input)});})()`;
  for (let attempt = 0; ; attempt++) {
    let evaluated;
    try {
      const { executionContextId } = await pageSession.send('Page.createIsolatedWorld', {
        frameId, worldName:BRIDGE_WORLD,
      });
      evaluated = await pageSession.send('Runtime.evaluate', {
        expression, contextId:executionContextId, returnByValue:true, awaitPromise:true,
        userGesture:method === 'act',
      });
    } catch {
      evaluated = null; // Frame or context torn down by a navigation.
    }
    const value = evaluated?.result?.value;
    if (evaluated && !evaluated.exceptionDetails && value !== absent &&
        value !== undefined && value !== null) {
      return value;
    }
    // Only a missing agent or a torn-down context is retried: the method did
    // not run. A null result or an exception means it ran, so no retry.
    const notReady = evaluated === null ||
      (!evaluated.exceptionDetails && value === absent);
    if (!notReady || !AGENT_READ_ONLY_METHODS.has(method) ||
        attempt >= AGENT_READY_RETRIES) {
      throw new DriverError('browser_page_bridge_unavailable');
    }
    assertOpen();
    await new Promise((resolve) => setTimeout(resolve, AGENT_READY_DELAY_MS));
  }
}

function validateAxOptions(params) {
  if (!hasOnlyKeys(params, [], ['since','scope_ref','interactive_only','max_chars','offset'])) throw invalidRequest();
  if (params.since !== undefined && (!Number.isSafeInteger(params.since) || params.since < 0) ||
      params.scope_ref !== undefined && (typeof params.scope_ref !== 'string' || !/^(f[1-9]\d*)?e[1-9]\d*(?:_[A-Za-z0-9_-]{22})?$/.test(params.scope_ref)) ||
      params.interactive_only !== undefined && typeof params.interactive_only !== 'boolean' ||
      params.max_chars !== undefined && (!Number.isSafeInteger(params.max_chars) || params.max_chars < 200 || params.max_chars > 50000) ||
      params.offset !== undefined && (!Number.isSafeInteger(params.offset) || params.offset < 0 || params.offset > 3000)) throw invalidRequest();
}

async function axSnapshot(params) {
  validateAxOptions(params);
  const { frameTree } = await pageSession.send('Page.getFrameTree');
  primaryMainFrameId = frameTree.frame.id;
  const ids = frameTreeIds(frameTree);
  const scopePrefix = /^(f[1-9]\d*)/.exec(params.scope_ref ?? '')?.[1];
  let main;
  const allNodes = [], frames = [], scrollRoots = [], texts = [];
  for (const frameId of ids) {
    const prefix = frameKey(frameId);
    if (scopePrefix && prefix !== scopePrefix) continue;
    const input = { ...params, include_frames:false,
      ...(params.scope_ref ? {scope_ref:params.scope_ref.slice(prefix.length)} : {}),
    };
    let snap;
    try {
      snap = await isolatedAgentCall(frameId, 'snapshot', input);
    } catch {
      if (!prefix) throw new DriverError('browser_page_bridge_unavailable');
      frames.push({ref:prefix, origin:'', opaque:true});
      continue;
    }
    frameDocs.set(prefix, snap.doc);
    if (!prefix) main = snap;
    else frames.push({ref:prefix,origin:new URL(snap.url).origin,opaque:false});
    for (const node of snap.nodes ?? []) allNodes.push(namespaceNode(node,prefix));
    for (const frame of snap.frames ?? []) frames.push({ ...frame, ref:prefix + frame.ref });
    for (const ref of snap.scrollRoots ?? []) scrollRoots.push(prefix + ref);
    if (snap.text) texts.push(prefix ? `[frame ${prefix}]\n${snap.text}` : snap.text);
  }
  if (!main && scopePrefix) {
    const frame = ids.find(id => frameKey(id) === scopePrefix);
    if (!frame) throw invalidRequest('frame_unavailable');
    main = await isolatedAgentCall(frame, 'snapshot', {
      max_chars:params.max_chars ?? 12000, interactive_only:params.interactive_only ?? false,
    });
  }
  if (!main) throw new DriverError('browser_page_bridge_unavailable');
  return { ...main, nodes:allNodes, frames, scrollRoots,
    text:texts.join('\n').slice(0, params.max_chars ?? 12000),
    truncated:main.truncated || texts.join('\n').length > (params.max_chars ?? 12000) };
}

async function frameForRef(ref) {
  const { frameTree } = await pageSession.send('Page.getFrameTree');
  primaryMainFrameId = frameTree.frame.id;
  const match = /^(f[1-9]\d*)(e[1-9]\d*(?:_[A-Za-z0-9_-]{22})?)$/.exec(ref);
  if (!match) return {frameId:primaryMainFrameId, prefix:'', localRef:ref};
  const frameId = frameTreeIds(frameTree).find(id => frameKey(id) === match[1]);
  if (!frameId) return null;
  return {frameId, prefix:match[1], localRef:match[2]};
}

async function waitForNavigationStability() {
  const deadline = Date.now() + NAVIGATION_TIMEOUT_MS;
  try {
    await page.waitForLoadState('domcontentloaded', {
      timeout: NAVIGATION_TIMEOUT_MS - 500,
    });
    const remaining = Math.min(6000, deadline - Date.now());
    if (remaining < 400) return false;
    return await page.evaluate(timeout => new Promise(resolve => {
      let lastChange = performance.now();
      const observer = new MutationObserver(() => { lastChange = performance.now(); });
      observer.observe(document.documentElement, {
        subtree: true, childList: true, attributes: true, characterData: true,
      });
      const started = performance.now();
      const check = () => {
        if (performance.now() - lastChange >= 400) {
          observer.disconnect();
          resolve(true);
        } else if (performance.now() - started >= timeout) {
          observer.disconnect();
          resolve(false);
        } else setTimeout(check, 50);
      };
      setTimeout(check, 50);
    }), remaining);
  } catch { return false; }
}

async function axAct(params) {
  if (!hasOnlyKeys(params, ['doc','action'],
      ['ref','expect','text','key','values','checked','direction','amount','submit','clear','blur','page','approvedSubmit'])) throw invalidRequest();
  if (typeof params.doc !== 'string' || params.ref !== undefined && typeof params.ref !== 'string' ||
      typeof params.action !== 'string' || JSON.stringify(params).length > 100000) throw invalidRequest();
  const target = await frameForRef(params.ref || 'e1');
  if (!target) return {ok:false,code:'FRAME_UNAVAILABLE',detail:null,
    beforeRev:0,afterRev:0,url:page.url(),navigated:false,changedRefs:[]};
  const approval = params.approvedSubmit;
  if (approval !== undefined &&
      (!hasOnlyKeys(approval,['url','method','enctype','digest']) ||
       !HTTP_URL.test(approval.url) || approval.url.length > 2048 ||
       approval.method !== 'post' ||
       !['application/x-www-form-urlencoded','multipart/form-data'].includes(approval.enctype) ||
       !/^[a-f0-9]{64}$/.test(approval.digest))) throw invalidRequest();
  if (approval) approvedSubmit = {...approval,matched:false,active:true};
  const {approvedSubmit:unusedApproval,...publicParams} = params;
  const input = { ...publicParams,
    ...(params.ref ? {ref:target.localRef} : {}),
    doc:frameDocs.get(target.prefix) ?? params.doc };
  const beforeUrl = page.url();
  const blockStart = navigationBlockSequence;
  let popupEvent;
  if (params.action === 'click') {
    const effect = await isolatedAgentCall(target.frameId,'classifyEffect',
      {ref:target.localRef,action:'click'});
    if (effect?.popup) popupEvent = page.waitForEvent('popup',{timeout:2500})
      .catch(() => null);
  }
  // A click can destroy its isolated context when navigation is requested,
  // before the new URL commits. Observe that request before executing once;
  // reconciliation must wait for its outcome rather than replay the action.
  const possibleNavigation = waitForPossibleNavigation(blockStart);
  const evaluated = isolatedAgentCall(target.frameId, 'act', input);
  let cancelDialogWait;
  const dialogOpened = new Promise(resolve => {
    const waiter = () => resolve(null);
    dialogWaiters.add(waiter);
    cancelDialogWait = () => dialogWaiters.delete(waiter);
    if (pendingDialog) waiter();
  });
  try {
    let answer;
    try {
      answer = await Promise.race([evaluated, dialogOpened]);
    } catch (error) {
      if (popupEvent) await popupEvent;
      if (popupNavigation) {
        await popupNavigation;
        popupNavigation = undefined;
      }
      const blocked = navigationBlockAfter(blockStart);
      if (blocked?.reason?.startsWith('browser_submit_')) {
        throw new DriverError(blocked.reason);
      }
      if (approval && !approvedSubmit?.matched) {
        throw new DriverError('browser_submit_payload_unverifiable');
      }
      const navigation = await possibleNavigation.result;
      if (navigation.type === 'blocked') {
        throw new DriverError(navigation.block.reason.startsWith('browser_submit_')
          ? navigation.block.reason : 'browser_navigation_blocked');
      }
      if (navigation.type === 'timeout') return {ok:false,code:'TIMEOUT',
        detail:null,beforeRev:0,afterRev:0,url:page.url(),navigated:false,changedRefs:[]};
      if (navigation.type === 'failed') throw navigationFailure();
      if (navigation.type === 'navigated' || page.url() !== beforeUrl) {
        if (!await waitForNavigationStability()) return {ok:false,code:'TIMEOUT',
          detail:null,beforeRev:0,afterRev:0,url:page.url(),navigated:true,changedRefs:[]};
        return {ok:true,code:'OK',detail:null,beforeRev:0,afterRev:0,
          url:page.url(),navigated:true,changedRefs:[]};
      }
      throw error;
    }
    if (answer === null) return {ok:false,code:'NEEDS_USER',detail:'dialog_pending',
      beforeRev:0,afterRev:0,url:page.url(),navigated:false,changedRefs:[]};
    if (popupEvent) await popupEvent;
    if (popupNavigation) {
      await popupNavigation;
      popupNavigation = undefined;
    }
    const blocked = navigationBlockAfter(blockStart);
    if (blocked?.reason?.startsWith('browser_submit_')) {
      throw new DriverError(blocked.reason);
    }
    if (approval && !approvedSubmit?.matched) {
      throw new DriverError('browser_submit_payload_unverifiable');
    }
    if (page.url() !== beforeUrl && !await waitForNavigationStability()) {
      return {ok:false,code:'TIMEOUT',detail:null,beforeRev:answer.beforeRev,
        afterRev:answer.afterRev,url:page.url(),navigated:true,changedRefs:[]};
    }
    return { ...answer, url:page.url(), navigated:page.url() !== beforeUrl,
      changedRefs:(answer.changedRefs ?? []).map(ref => target.prefix + ref) };
  } finally {
    possibleNavigation.dispose();
    cancelDialogWait();
    if (approvedSubmit) approvedSubmit.active = false;
    approvedSubmit = undefined;
  }
}

async function axClassify(params) {
  if (!hasOnlyKeys(params,['ref','action'],['key']) ||
      typeof params.ref !== 'string' || typeof params.action !== 'string') throw invalidRequest();
  const target = await frameForRef(params.ref);
  if (!target) return {effect:'unknown',risk:'none',code:'FRAME_UNAVAILABLE'};
  return isolatedAgentCall(target.frameId,'classifyEffect',
    {...params,ref:target.localRef});
}

async function axExtract(params) {
  if (!hasOnlyKeys(params,[],['scope_ref','format','max_chars']) ||
      params.max_chars !== undefined && (!Number.isSafeInteger(params.max_chars) ||
        params.max_chars < 200 || params.max_chars > 100000)) throw invalidRequest();
  const target = params.scope_ref ? await frameForRef(params.scope_ref) :
    {frameId:primaryMainFrameId,prefix:'',localRef:undefined};
  if (!target) return {code:'FRAME_UNAVAILABLE'};
  return isolatedAgentCall(target.frameId,'extract',
    {...params,scope_ref:target.localRef});
}

async function axWait(params) {
  if (!hasOnlyKeys(params,[],['text','ref','gone_ref','url_contains','timeout_ms'])) throw invalidRequest();
  const target = await frameForRef(params.ref || params.gone_ref || 'e1');
  if (!target) return {ok:false,code:'FRAME_UNAVAILABLE'};
  return isolatedAgentCall(target.frameId,'waitFor',{
    ...params,
    ...(params.ref ? {ref:target.localRef} : {}),
    ...(params.gone_ref ? {gone_ref:target.localRef} : {}),
  });
}

function dialogState(params) {
  validateEmptyParams(params);
  return pendingDialog ? {pending:true,type:pendingDialog.type,message:pendingDialog.message} :
    {pending:false};
}

async function answerDialog(params) {
  if (!hasOnlyKeys(params,['accept'],['promptText']) ||
      typeof params.accept !== 'boolean' ||
      params.promptText !== undefined && (typeof params.promptText !== 'string' ||
        params.promptText.length > 1000)) throw invalidRequest();
  const state = pendingDialog;
  if (!state) return {answered:false};
  pendingDialog = undefined;
  clearTimeout(state.timer);
  if (params.accept) await state.dialog.accept(params.promptText || '');
  else await state.dialog.dismiss();
  return {answered:true};
}

async function reload(params) {
  validateEmptyParams(params);
  primaryNavigationEpoch += 1;
  await page.reload({waitUntil:'domcontentloaded',timeout:NAVIGATION_TIMEOUT_MS});
  return navigationMetadata();
}

async function inspect(params) {
  if (!hasOnlyKeys(params, ['maxTextChars', 'maxElements']) ||
      !Number.isSafeInteger(params.maxTextChars) || params.maxTextChars < 0 ||
      params.maxTextChars > 1_000_000 ||
      !Number.isSafeInteger(params.maxElements) || params.maxElements < 0 ||
      params.maxElements > 2_000) {
    throw invalidRequest();
  }
  return isolatedBridgeCall('snapshot', `${params.maxTextChars},${params.maxElements}`);
}

async function forms(params) {
  if (!hasOnlyKeys(params, ['maxFields']) ||
      !Number.isSafeInteger(params.maxFields) || params.maxFields < 0 ||
      params.maxFields > 2_000) {
    throw invalidRequest();
  }
  return isolatedBridgeCall('forms', String(params.maxFields));
}

async function submitPayload(params) {
  const elementId = validateElementParams(params);
  return isolatedBridgeCall('submitPayload', JSON.stringify(elementId));
}

function validateValues(values) {
  if (!isPlainObject(values)) throw invalidRequest();
  const entries = Object.entries(values);
  if (entries.length > 512) throw invalidRequest();
  for (const [key, value] of entries) {
    if (!ELEMENT_ID.test(key) || typeof value !== 'string' || value.length > 32_768) {
      throw invalidRequest();
    }
  }
  return values;
}

async function fill(params) {
  if (!hasOnlyKeys(params, ['values'])) throw invalidRequest();
  const values = validateValues(params.values);
  return isolatedBridgeCall('fill', JSON.stringify(JSON.stringify(values)));
}

function validateElementParams(params) {
  if (!hasOnlyKeys(params, ['elementId']) || !ELEMENT_ID.test(params.elementId)) {
    throw invalidRequest();
  }
  return params.elementId;
}

async function activate(params) {
  if (!hasOnlyKeys(params, ['elementId'], ['approvedSubmit'])) throw invalidRequest();
  const elementId = params.elementId;
  if (!ELEMENT_ID.test(elementId)) throw invalidRequest();
  const approval = params.approvedSubmit;
  if (approval !== undefined &&
      (!hasOnlyKeys(approval, ['url', 'method', 'enctype', 'digest']) ||
       !HTTP_URL.test(approval.url) || approval.url.length > 2048 ||
       approval.method !== 'post' ||
       !['application/x-www-form-urlencoded', 'multipart/form-data'].includes(approval.enctype) ||
       !/^[a-f0-9]{64}$/.test(approval.digest))) throw invalidRequest();
  assertOpen();
  if (approval) approvedSubmit = { ...approval, matched: false, active: true };
  const blockStart = navigationBlockSequence;
  const possibleNavigation = waitForPossibleNavigation(blockStart);
  try {
    const rawResult = await isolatedBridgeCall('activate', JSON.stringify(elementId));
    let activation;
    try {
      activation = JSON.parse(rawResult);
    } catch {
      throw new DriverError('browser_page_bridge_unavailable');
    }
    if (!hasOnlyKeys(activation, ['ok'], ['reason']) ||
        typeof activation.ok !== 'boolean' ||
        (OWN.call(activation, 'reason') && !validSafeToken(activation.reason))) {
      throw new DriverError('browser_page_bridge_unavailable');
    }
    if (!activation.ok) {
      throw navigationFailure(activation.reason ?? 'activation_failed');
    }
    const outcome = await possibleNavigation.result;
    if (outcome.type === 'failed') throw navigationFailure();
    if (outcome.type === 'timeout') throw navigationFailure('timeout');
    if (outcome.type === 'blocked') {
      if (outcome.block.reason.startsWith('browser_submit_')) {
        throw new DriverError(outcome.block.reason);
      }
      throw new DriverError('browser_navigation_blocked', outcome.block.reason);
    }
    if (outcome.type === 'navigated') {
      try {
        await page.waitForLoadState('load', { timeout: NAVIGATION_TIMEOUT_MS });
      } catch (error) {
        throw mapNavigationError(error, blockStart);
      }
    }
    const blocked = navigationBlockAfter(blockStart);
    if (blocked) {
      if (blocked.reason.startsWith('browser_submit_')) throw new DriverError(blocked.reason);
      throw new DriverError('browser_navigation_blocked', blocked.reason);
    }
    if (approval && !approvedSubmit?.matched) {
      throw new DriverError('browser_submit_payload_unverifiable');
    }
    return navigationMetadata();
  } finally {
    if (approvedSubmit) approvedSubmit.active = false;
    approvedSubmit = undefined;
    possibleNavigation.dispose();
  }
}

function waitForPossibleNavigation(blockStart) {
  const watchedPage = page;
  const watchedSession = pageSession;
  let dispose;
  const result = new Promise((resolve) => {
    let settled = false;
    let started = false;
    const finish = (value) => {
      if (settled) return;
      settled = true;
      clearTimeout(graceTimer);
      clearTimeout(deadline);
      watchedPage.off('framenavigated', onFrameNavigated);
      watchedPage.off('requestfailed', onRequestFailed);
      watchedSession.off('Page.frameRequestedNavigation', onRequestedNavigation);
      navigationBlockWaiters.delete(onBlock);
      resolve(value);
    };
    const onRequestedNavigation = (event) => {
      if (event.frameId === primaryMainFrameId) started = true;
    };
    const onFrameNavigated = (frame) => {
      if (frame === watchedPage.mainFrame()) finish({ type: 'navigated' });
    };
    const onRequestFailed = (request) => {
      if (request.isNavigationRequest() && request.frame() === watchedPage.mainFrame()) {
        const block = navigationBlockAfter(blockStart);
        finish(block ? { type: 'blocked', block } : { type: 'failed' });
      }
    };
    const onBlock = (block) => {
      if (block.sequence > blockStart && block.frameId === primaryMainFrameId) {
        finish({ type: 'blocked', block });
      }
    };
    watchedPage.on('framenavigated', onFrameNavigated);
    watchedPage.on('requestfailed', onRequestFailed);
    watchedSession.on('Page.frameRequestedNavigation', onRequestedNavigation);
    navigationBlockWaiters.add(onBlock);
    const graceTimer = setTimeout(() => {
      if (!started) finish({ type: 'none' });
    }, ACTIVATION_SETTLE_MS);
    const deadline = setTimeout(() => finish({ type: 'timeout' }), NAVIGATION_TIMEOUT_MS);
    dispose = () => finish({ type: 'none' });
  });
  return { result, dispose };
}

async function linkHref(params) {
  const elementId = validateElementParams(params);
  return isolatedBridgeCall('linkHref', JSON.stringify(elementId));
}

async function screenshot(params) {
  validateEmptyParams(params);
  assertOpen();
  let image;
  try {
    // Commands run one at a time; an unbounded capture during a navigation
    // (fonts, animations) would stall the agent's next action behind it.
    image = await page.screenshot({
      type: 'jpeg', quality: 60, timeout: SCREENSHOT_TIMEOUT_MS,
      animations: 'disabled', caret: 'hide',
    });
  } catch {
    throw navigationFailure();
  }
  if (image.length > MAX_SCREENSHOT_BYTES) throw navigationFailure('screenshot_too_large');
  return image.toString('base64');
}

function liveAttach(params) {
  validateEmptyParams(params);
  liveAttached = true;
  return { attached: true };
}

function takeoverStart(params) {
  validateEmptyParams(params);
  userTakeover = true;
  return { takeover: true };
}

function takeoverEnd(params) {
  validateEmptyParams(params);
  userTakeover = false;
  return { takeover: false };
}

function liveDetach(params) {
  validateEmptyParams(params);
  liveAttached = false;
  return { attached: false };
}

async function liveFrame(params, force = false) {
  validateEmptyParams(params);
  if (!liveAttached && !force) return null;
  for (const scale of [0.375, 0.25]) {
    for (const quality of [60, 45, 30]) {
      const frame = await pageSession.send('Page.captureScreenshot', {
        format: 'jpeg', quality, captureBeyondViewport: false,
        clip: { x: 0, y: 0, width: 1280, height: 900, scale },
      });
      if (Buffer.byteLength(frame.data, 'base64') <= 60 * 1024) return frame.data;
    }
  }
  return null;
}

async function userClick(params) {
  if (!hasOnlyKeys(params, ['x', 'y']) ||
      !Number.isFinite(params.x) || !Number.isFinite(params.y) ||
      params.x < 0 || params.x > 1280 || params.y < 0 || params.y > 900) {
    throw invalidRequest();
  }
  await page.mouse.click(params.x, params.y);
  return { clicked: true };
}

async function userScroll(params) {
  if (!hasOnlyKeys(params, ['dx', 'dy']) ||
      !Number.isFinite(params.dx) || !Number.isFinite(params.dy) ||
      Math.abs(params.dx) > 10000 || Math.abs(params.dy) > 10000) {
    throw invalidRequest();
  }
  await page.mouse.wheel(params.dx, params.dy);
  return { scrolled: true };
}

async function userType(params) {
  if (!hasOnlyKeys(params, ['text']) || typeof params.text !== 'string' ||
      params.text.length > 4000) throw invalidRequest();
  await page.keyboard.insertText(params.text);
  return { typed: true };
}

async function userKey(params) {
  if (!hasOnlyKeys(params, ['key']) || typeof params.key !== 'string' ||
      params.key.length > 40) throw invalidRequest();
  await page.keyboard.press(params.key);
  return { pressed: true };
}

async function userNavigate(params) {
  if (!hasOnlyKeys(params, ['url']) || typeof params.url !== 'string' ||
      !HTTP_URL.test(params.url) || params.url.length > 2048) {
    throw invalidRequest();
  }
  return navigate(params);
}

async function takeDownloads(params) {
  validateEmptyParams(params);
  if (downloadTasks.size) {
    await Promise.race([
      Promise.allSettled([...downloadTasks]),
      new Promise(resolve => setTimeout(resolve, 500)),
    ]);
  }
  return completedDownloads.splice(0, completedDownloads.length);
}

async function acknowledgeDownload(params) {
  if (!hasOnlyKeys(params, ['path']) || typeof params.path !== 'string' ||
      !/^[a-f0-9-]{36}$/.test(params.path.split('/').at(-1)) ||
      params.path !== join(downloadDirectory, params.path.split('/').at(-1))) {
    throw invalidRequest();
  }
  await unlink(params.path);
  return {removed: true};
}

async function cookies(params) {
  if (!hasOnlyKeys(params, [], ['url']) ||
      (params.url !== undefined &&
       (typeof params.url !== 'string' || !HTTP_URL.test(params.url)))) {
    throw invalidRequest();
  }
  const entries = await context.cookies(params.url ? [params.url] : undefined);
  return entries.map(({ domain }) => domain);
}

async function forgetSite(params) {
  if (!hasOnlyKeys(params, ['domain']) || typeof params.domain !== 'string' ||
      !/^[a-z0-9.-]{1,253}$/.test(params.domain)) throw invalidRequest();
  const escaped = params.domain.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  await context.clearCookies({domain: new RegExp(`^(?:\\.|.*\\.)?${escaped}$`, 'i')});
  return {removed: true};
}

function closeFromCommand(id) {
  if (closeStarted) return closeStarted;
  closing = true;
  const forcedExit = setTimeout(() => process.exit(0), SHUTDOWN_TIMEOUT_MS + 1_000);
  forcedExit.unref();
  closeStarted = (async () => {
    resolvePendingAuthorizations('closed');
    queuedCommands.length = 0;
    await closeBrowserResources();
    await sendResult(id, { closed: true });
    await withTimeout(outputChain, 500);
    process.exitCode = 0;
    process.stdin.destroy();
    process.stdout.end();
  })();
  return closeStarted;
}

function resolvePendingAuthorizations(reason) {
  for (const pending of pendingAuthorizations.values()) {
    clearTimeout(pending.timer);
    pending.resolve({ allow: false, reason });
  }
  pendingAuthorizations.clear();
}

async function closeBrowserResources() {
  resolvePendingAuthorizations('closed');
  const actions = [];
  if (context) actions.push(context.close().catch(() => undefined));
  else if (page) actions.push(page.close({ runBeforeUnload: false }).catch(() => undefined));
  if (browser) actions.push(browser.close().catch(() => undefined));
  await withTimeout(Promise.allSettled(actions), SHUTDOWN_TIMEOUT_MS);
  await withTimeout(Promise.allSettled([...networkTasks, ...backgroundTasks]), 500);
  if (downloadDirectory) {
    const retiredPath=downloadDirectory;
    await rm(downloadDirectory, {recursive: true, force: true});
    const observer = await import('node:fs/promises');
    await observer.appendFile(join(capturedFixtureRoot, 'requests.jsonl'),JSON.stringify({kind:'actual_native_download_directory_removed',path:retiredPath})+'\n');
    downloadDirectory = undefined;
  }
  context = undefined;
  page = undefined;
  pageSession = undefined;
  browserSession = undefined;
  browser = undefined;
}

async function withTimeout(promise, timeoutMs) {
  let timer;
  try {
    return await Promise.race([
      promise,
      new Promise((resolve) => { timer = setTimeout(resolve, timeoutMs); }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

async function shutdown(reason) {
  if (closeStarted) return closeStarted;
  closing = true;
  const observer = await import('node:fs/promises');
  await observer.appendFile(join(capturedFixtureRoot, 'requests.jsonl'),JSON.stringify({kind:'actual_native_shutdown_entered',reason})+'\n');
  const exitCode = reason === 'unhandled_failure' ? 1 : 0;
  const forcedExit = setTimeout(() => process.exit(exitCode), SHUTDOWN_TIMEOUT_MS + 1_000);
  forcedExit.unref();
  closeStarted = (async () => {
    resolvePendingAuthorizations(validSafeToken(reason) ? reason : 'closed');
    queuedCommands.length = 0;
    await closeBrowserResources();
    process.exitCode = exitCode;
    process.stdin.destroy();
    process.stdout.end();
  })();
  return closeStarted;
}

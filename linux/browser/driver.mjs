import { AsyncLocalStorage } from 'node:async_hooks';
import { isAbsolute, join } from 'node:path';
import { createHash, randomBytes } from 'node:crypto';
import { BrowserTabs, TabError } from './tabs.mjs';
import { nativeAction } from './native_actions.mjs';
import { uploadFile, validUploadFile, acceptsUpload, uploadFactsFunction, setPlaywrightUpload } from './upload_transport.mjs';
import { NativeDownloads, createDownloadScratch } from './download_streams.mjs';
import { TextDecoder } from 'node:util';
import { fileURLToPath } from 'node:url';
import { constants as fsConstants, openSync, fstatSync, closeSync,
  readFileSync, writeSync } from 'node:fs';

// No native browser can start until this exact helper enrolls itself and the
// owning parent independently validates its actual birth and kernel member.
// These controls exist only on the private process channel, never in a page.
const nativeOwner = enrollNativeOwner();
let nativeOwnerAdmitted = false;

function enrollNativeOwner() {
  let cgroupFd;
  try {
    const token = process.env.UNBOUND_BROWSER_OWNER;
    const cgroup = process.env.UNBOUND_BROWSER_CGROUP;
    if (!/^[a-f0-9]{32}$/.test(token ?? '') ||
        !isAbsolute(cgroup ?? '') || cgroup.includes('\0')) throw new Error();
    const flags = fsConstants.O_RDONLY | fsConstants.O_DIRECTORY |
      fsConstants.O_NOFOLLOW | fsConstants.O_CLOEXEC;
    cgroupFd = openSync(cgroup, flags);
    const cg = fstatSync(cgroupFd, { bigint: true });
    if (!cg.isDirectory() ||
        String(cg.dev) !== process.env.UNBOUND_BROWSER_CGROUP_DEV ||
        String(cg.ino) !== process.env.UNBOUND_BROWSER_CGROUP_INO) throw new Error();
    const control = openSync(`/proc/self/fd/${cgroupFd}/cgroup.procs`,
      fsConstants.O_WRONLY | fsConstants.O_NOFOLLOW | fsConstants.O_CLOEXEC);
    try {
      // Kernel-defined zero moves the writing process, not a recyclable PID.
      if (writeSync(control, '0') !== 1) throw new Error();
    } finally { closeSync(control); }
    // Match the owner: eight tabs + sixteen isolated frames + download measured
    // 379 tasks. The bounded 512 ceiling also covers renderer thread bursts.
    for (const [name, value] of Object.entries({ 'memory.max': '2147483648',
      'memory.swap.max': '0', 'memory.oom.group': '1', 'pids.max': '512' })) {
      if (readFileSync(`/proc/self/fd/${cgroupFd}/${name}`, 'utf8').trim() !== value) throw new Error();
    }
    if (readFileSync('/proc/self/cgroup', 'utf8').trim() !==
        `0::${cgroup.slice('/sys/fs/cgroup'.length)}`) throw new Error();
    process.stdout.write(`${JSON.stringify({ event: 'owner_ready', token,
      pid: process.pid, cgroupDev: String(cg.dev), cgroupIno: String(cg.ino) })}\n`);
    return { token, cgroup, cgroupFd };
  } catch {
    // The parent keeps its exact directories and descriptors until child exit
    // and kernel emptiness; even failed bootstrap never authorizes launch.
    process.stderr.write('browser_owner_admission_failed\n');
    process.exit(1);
  }
}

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

let tabs;
let stoppingTabs = () => false;
let humanGestureDepth = 0;
const tabOwners = new Map();
const popupSubmitClaims = new Map();
const popupAdmissions = new Map();
let popupCleanupPending = false;
const nativeTabOwners = new Map();
const tabExecution = new AsyncLocalStorage();
function tabState() {
  const state = tabExecution.getStore() ?? tabOwners.get(tabs?.activeId);
  if (!state) throw new TabError('tab_unknown');
  return state;
}
async function prepareTab(nativePage, id, params) {
  const state = {id, page: undefined, pageSession: undefined, primaryMainFrameId: undefined, primaryDocumentUrl: undefined, primaryDocumentLoaderId: undefined, primaryDocumentEpoch: 0, primaryNavigationEpoch: 0, pendingDialog: undefined, frameNames: new Map(), nextFrameName: 0, primaryFrameIds: new Set(), frameDocs: new Map(), consoleMessages: [], jsErrors: [], documentRequests: new Map(), navigationBlockSequence: 0, lastPrimaryNavigationBlock: undefined, navigationSettlementFailed: false, blockedPrimaryNavigations: new Set(), navigationBlockWaiters: new Set(), dialogWaiters: new Set(), approvedSubmit: undefined, nativeCdpPending: undefined, snapshotPages: new Map(), snapshotPageSequence: 0, observationNodes: new Map(), observationObjects: new Set(), observationDoc: undefined, references: new Map()};
  state.page = nativePage;
  tabOwners.set(id, state); nativeTabOwners.set(nativePage, state);
  return tabExecution.run(state, async () => {
    const onPage = (event, callback) => nativePage.on(event, (...args) => tabExecution.run(state, () => callback(...args)));
    const onCdp = (event, callback) => state.pageSession.on(event, (...args) => tabExecution.run(state, () => callback(...args)));
    // Native denial/Stop can close a provisional page during setup, before
    // its first CDP reply. Retire that owner from the first admitted event.
    onPage('close', () => {
      state.primaryFrameIds.clear();
      state.references.clear(); state.snapshotPages.clear();
      state.observationNodes.clear(); state.observationObjects.clear();
      state.approvedSubmit = undefined;
      tabOwners.delete(id); nativeTabOwners.delete(nativePage);
    });
    onPage('console', (message) => ringAdd(tabState().consoleMessages,
      {type:message.type(),text:message.text().slice(0,1000)}));
    onPage('pageerror', (error) => ringAdd(tabState().jsErrors,
      {message:String(error.message).slice(0,1000),source:'exception'}));
    onPage('framenavigated', (frame) => {
      if (frame === tabState().page.mainFrame()) {
        tabState().consoleMessages.length = 0;
        tabState().jsErrors.length = 0;
      }
      if (!liveAttached || frame !== state.page.mainFrame() || tabs?.activeId !== id) return;
      const selection = tabs.selectionIdentity;
      trackBackground((async () => {
        await tabState().page.waitForLoadState('domcontentloaded', {timeout:NAVIGATION_TIMEOUT_MS});
        if (!liveAttached || closing || tabs?.activeId !== id || tabs.selectionIdentity !== selection) return;
        const state = await navigationMetadata();
        if (state.url.length > 2048) return;
        state.title = state.title.slice(0, 300);
        await enqueueOutput({event:'live_navigated', ...state});
      })());
    });
    tabState().pageSession = await context.newCDPSession(tabState().page);
    await tabState().pageSession.send('Page.enable');
    onCdp('Network.requestWillBeSent', event => {
      if (event.type !== 'Document') return;
      tabState().documentRequests.set(event.requestId, { frameId: event.frameId,
        loaderId: event.loaderId });
      if (tabState().documentRequests.size > 200) tabState().documentRequests.delete(tabState().documentRequests.keys().next().value);
    });
    await tabState().pageSession.send('Network.enable');
    await tabState().pageSession.send('Page.addScriptToEvaluateOnNewDocument', {
      source: params.bridgeSource,
      worldName: BRIDGE_WORLD,
    });
    if (interactiveMode) {
      await tabState().pageSession.send('Page.addScriptToEvaluateOnNewDocument', {
        source: params.agentSource,
        worldName: BRIDGE_WORLD,
      });
    }
    await refreshPrimaryFrames();
    for (const frameId of tabState().primaryFrameIds) {
      const { executionContextId } = await tabState().pageSession.send('Page.createIsolatedWorld', {frameId, worldName: BRIDGE_WORLD});
      await tabState().pageSession.send('Runtime.evaluate', {contextId: executionContextId, expression: params.bridgeSource});
      if (interactiveMode) await tabState().pageSession.send('Runtime.evaluate', {contextId: executionContextId, expression: params.agentSource});
    }
    onCdp('Page.frameAttached', ({ frameId }) => tabState().primaryFrameIds.add(frameId));
    onCdp('Page.frameDetached', ({ frameId }) => tabState().primaryFrameIds.delete(frameId));
    onCdp('Page.frameNavigated', ({ frame }) => {
      tabState().primaryFrameIds.add(frame.id);
      if (!frame.parentId) {
        tabState().primaryMainFrameId = frame.id;
        tabState().primaryDocumentUrl = frame.url;
        tabState().primaryDocumentLoaderId = frame.loaderId;
        tabState().primaryDocumentEpoch += 1;
      }
    });
    onCdp('Page.frameRequestedNavigation', (event) => {
      if (event.frameId === tabState().primaryMainFrameId) tabState().primaryNavigationEpoch += 1;
      if (isHttpProtocol(event.url)) return;
      const owner = navigationOwner();
      trackBackground(blockDisallowedDocumentNavigation(event, owner));
    });

    onPage('dialog', () => { for (const waiter of state.dialogWaiters) waiter(); });
    nativePage.setDefaultNavigationTimeout(NAVIGATION_TIMEOUT_MS);
    nativePage.setDefaultTimeout(NAVIGATION_TIMEOUT_MS);
    const popup = popupAdmissions.get(state.primaryMainFrameId);
    if (popup) { popup.tabId = id; popup.resolve(id); }
  });
}

let browser;
let chromium;
let browserSession;
let context;

let bridgeName;
let agentName;
let interactiveMode = false;
const authorizedHosts = new Map();

let initialized = false;
let initializeAttempted = false;
let closing = false;
let closeStarted;
let outputChain = Promise.resolve();
let commandRunning = false;
let authorizationCounter = 0;

let liveAttached = false;
let userTakeover = false;
let downloads;
let downloadScratch;
// GUID receipts retain their physical tab after selection or tab closure. The
// native stage owns the bytes until exact acknowledgement or group retirement.
const nativeDownloadOwners = new Map();

const queuedCommands = [];
const SCREENSHOT_TIMEOUT_MS = 2500;
let lastCommandId = 0;
const pendingAuthorizations = new Map();
const networkTasks = new Set();
const backgroundTasks = new Set();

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
  if (error instanceof DriverError || error instanceof TabError) {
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
  if (initialized && tabs?.activeId && tabState().navigationSettlementFailed) throw navigationFailure('navigation_settlement_failed');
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
  if (!nativeOwnerAdmitted) {
    try {
      if (!hasOnlyKeys(value, ['ownerAck', 'stage', 'stageDev', 'stageIno']) ||
          value.ownerAck !== nativeOwner.token || !isAbsolute(value.stage) ||
          value.stage.length > 4096 || value.stage.includes('\0') ||
          !/^[0-9]{1,20}$/.test(value.stageDev) ||
          !/^[0-9]{1,20}$/.test(value.stageIno) ||
          readFileSync('/proc/self/cgroup', 'utf8').trim() !==
            `0::${nativeOwner.cgroup.slice('/sys/fs/cgroup'.length)}`) throw new Error();
      // Stage access is impossible before actual cgroup enrollment and the
      // independently validated parent's final private admission ACK.
      const fd = openSync(value.stage, fsConstants.O_RDONLY |
        fsConstants.O_DIRECTORY | fsConstants.O_NOFOLLOW);
      nativeOwner.stageFd = fd;
      const stage = fstatSync(fd, { bigint: true });
      if (!stage.isDirectory() || (stage.mode & 0o777n) !== 0o700n ||
          String(stage.dev) !== value.stageDev || String(stage.ino) !== value.stageIno) throw new Error();
      nativeOwner.stage = value.stage;
      nativeOwnerAdmitted = true;
      void enqueueOutput({ event: 'owner_stage_ready', token: nativeOwner.token,
        pid: process.pid, stageDev: String(stage.dev), stageIno: String(stage.ino) });
    } catch {
      emitDiagnostic('browser_owner_ack_required');
      void shutdown('owner_ack_required');
    }
    return;
  }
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
  // Close fences new dialog actions too. Authorization replies and trusted
  // dismiss-on-close cleanup retain their separate settlement path.
  if (closing) {
    void sendError(value.id, navigationFailure('closed'));
    return;
  }
  if (value.method === 'answerDialog' || value.method === 'dialogState') {
    void executeCommand(value.method, value.params).then(
      (result) => sendResult(value.id, result),
      (error) => sendError(value.id, error),
    );
    return;
  }
  // Refuse at receipt: answering a dialog must never release a refused call.
  if (pageCallBlockedByDialog(value.method)) {
    void sendError(value.id, new DriverError('dialog_pending'));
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

const pageReadOwner = new AsyncLocalStorage();
function requireCurrentRead(owner=pageReadOwner.getStore()) {
  if(owner && (!owner.active || Date.now()>=owner.deadline)) {
    throw new DriverError('browser_page_bridge_unavailable','timeout');
  }
}
async function pageCdpCall(method,args) {
  const owner=pageReadOwner.getStore();requireCurrentRead(owner);
  const pending=tabState().pageSession.send(method,args);
  const answer=owner ? await boundedPageRead(pending,owner.deadline-Date.now()) : await pending;
  requireCurrentRead(owner);return answer;
}
async function boundedPageRead(pending,within) {
  let timer;
  try {
    return await Promise.race([pending,new Promise((resolve,reject)=>{
      timer=setTimeout(()=>reject(new DriverError('browser_page_bridge_unavailable','timeout')),Math.max(0,within));
    })]);
  } finally {clearTimeout(timer);}
}
async function runPageRead(work,within=6000) {
  const owner={active:true,deadline:Date.now()+within};
  return pageReadOwner.run(owner,async()=>{
    try {return await boundedPageRead(work(),within);}
    finally {owner.active=false;}
  });
}

async function settleBlockedPrimaryNavigations() {
  // A denied primary request may still commit Chromium's local error
  // document after Fetch.failRequest resolves. Retain it before the next
  // queued command as well as before the current command's protocol reply.
  while (tabState().blockedPrimaryNavigations.size) {
    const pending = tabState().blockedPrimaryNavigations.values().next().value;
    const settled = await pending;
    tabState().blockedPrimaryNavigations.delete(pending);
    if (!settled) {
      tabState().navigationSettlementFailed = true;
      emitDiagnostic('browser_navigation_settlement_failed');
    }
  }
  assertOpen();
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
        if (browserSession) await settleDeniedPopups();
        if (command.method === 'initialize' || command.method.startsWith('tabs')) {
          result = await executeCommand(command.method,
            command.params);
        } else {
          await tabs.settle();
          const owner = tabOwners.get(tabs.activeId);
          result = await tabExecution.run(owner, async () => {
            await settleBlockedPrimaryNavigations();
        result = await executeCommand(command.method, command.params);
            await settleBlockedPrimaryNavigations();
            return result;
          });
        }
      } catch (failure) {
        error = failure;
      }
      try {
        if (tabs?.activeId) await settleBlockedPrimaryNavigations();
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

function pageCallBlockedByDialog(method) {
  // Tab controls retain access to other pages and exact dialog/Stop ownership.
  return method !== 'initialize' && !method.startsWith('tabs') &&
    method !== 'answerDialog' && method !== 'dialogState' &&
    Boolean(tabs?.activeId && tabs.pendingDialog(tabs.activeId));
}

async function executeCommand(method, params) {
  if (!initialized && method !== 'initialize') throw invalidRequest('not_initialized');
  // A dialog may open while this call waits behind another page operation.
  if (pageCallBlockedByDialog(method)) throw new DriverError('dialog_pending');
  if (initialized && tabs?.activeId && tabState().navigationSettlementFailed) throw navigationFailure('navigation_settlement_failed');
  if (initializeAttempted && method === 'initialize') {
    throw invalidRequest('initialize_already_attempted');
  }
  switch (method) {
    case 'initialize': return initialize(params);
    case 'tabsList': case 'tabsOpen': case 'tabsSwitch': case 'tabsClose': return tabCommand(method, params);
    case 'navigate': return navigate(params);
    case 'inspect': return runPageRead(()=>inspect(params));
    case 'forms': return runPageRead(()=>forms(params));
    case 'submitPayload': return submitPayload(params);
    case 'fill': return fill(params);
    case 'activate': return activate(params);
    case 'linkHref': return runPageRead(()=>linkHref(params));
    case 'screenshot': return screenshot(params);
    case 'back': return historyNavigate(params, 'back');
    case 'forward': return historyNavigate(params, 'forward');
    case 'axObservationTarget': return runPageRead(()=>observationTarget(params));
    case 'axObservationCdp': return runPageRead(()=>observationCdp(params));
    case 'axSanitize': return runPageRead(()=>observationSanitize(params));
    case 'axCoordinate': {
        if(!hasOnlyKeys(params,['doc','x','y']) || typeof params.doc!=='string' ||
          !Number.isFinite(params.x) || !Number.isFinite(params.y))throw invalidRequest();
        return runPageRead(async()=>{
          const target=await frameForRef('e1');
          return isolatedAgentCall(target.frameId,'coordinateRef',params);
        });
      }
      case 'axSnapshot': return runPageRead(async () => bindSnapshot(await axSnapshot(params)));
    case 'getImages': return runPageRead(()=>getImages(params));
    case 'annotations': return runPageRead(()=>annotations(params));
    case 'console': return consoleOutput(params);
    case 'axUploadInspect': return runPageRead(() => inspectUpload(params));
    case 'axUploadPermit': return mintUploadPermit(params);
    case 'axUploadChunk': return uploadChunk(params);
    case 'axUpload': return assignUpload(params);
    case 'axAct': {
      return actionWithPopups(() => axAct(params));
    }
    case 'axClassify': return runPageRead(()=>axClassify(params));
    case 'axExtract': return runPageRead(()=>axExtract(params));
    case 'axWait': return runPageRead(()=>axWait(params),Math.max(6000,(params.timeout_ms || 5000)+1000));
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
    ['agentName', 'agentSource', 'persistent', 'profileDir', 'runId', 'sessionId'],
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
    stage = 'engine_scratch';
    // Production profiles and executables must remain outside the private /tmp
    // mount; reject hidden locators rather than silently creating a new profile.
    if ([params.browserExecutable, params.persistent ? params.profileDir : undefined]
        .some(value => value === '/tmp' || value?.startsWith('/tmp/'))) {
      throw navigationFailure('engine_scratch_locator_hidden');
    }
    downloadScratch = await createDownloadScratch(process.env.UNBOUND_BROWSER_PARENT_MNT);
    stage = 'engine_launch';
    const launch = {
      executablePath: fileURLToPath(new URL('./chromium.sh', import.meta.url)),
      chromiumSandbox: true,
      headless: true,
      timeout: LAUNCH_TIMEOUT_MS,
      downloadsPath: downloadScratch.directory,
      ignoreDefaultArgs: ['--disable-popup-blocking'],
      // Chromium's systemd portal may otherwise migrate its browser process
      // outside our subtree. An explicit private nonexistent bus has no
      // autodiscovery fallback; this headless helper has no desktop bus needs.
      env: { ...Object.fromEntries(Object.entries(process.env)
        .filter(([key]) => !key.startsWith('UNBOUND_BROWSER_'))),
        UNBOUND_BROWSER_EXECUTABLE: params.browserExecutable,
        // Keep Chromium's singleton socket below its Unix path-length limit.
        TMPDIR: '/tmp',
        DBUS_SESSION_BUS_ADDRESS: `unix:path=${join(nativeOwner.stage, 'no-desktop-bus')}` },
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
    if (!context.pages().length) await context.newPage();
    browserSession = await browser.newBrowserCDPSession();
    browserSession.on('Target.targetCreated', ({targetInfo}) => {
      if (targetInfo.type !== 'page' || !targetInfo.openerId) return;
      const owner = [...tabOwners.values()].find(state => state.primaryMainFrameId === targetInfo.openerId);
      let resolve, resolveDestroyed;
      const popup = {targetId:targetInfo.targetId,createdAt:Date.now(),ready:new Promise(done => {resolve=done;}),
        destroyed:new Promise(done => {resolveDestroyed=done;}), resolve:undefined, resolveDestroyed:undefined};
      popup.resolve = resolve;
      popup.resolveDestroyed = resolveDestroyed;
      popupAdmissions.set(targetInfo.targetId, popup);
      owner?.popupReceipt?.add(popup);
      const approval = owner?.approvedSubmit;
      // Only a new popup from this action's opener can carry its first POST.
      // Existing siblings, frames and later windows cannot borrow the permit.
      if (!approval?.active || approval.matched || approval.popupTargetId) return;
      approval.popupTargetId = targetInfo.targetId;
      popupSubmitClaims.set(targetInfo.targetId, {owner, approval, firstDocumentSeen:false});
    });
    browserSession.on('Target.targetDestroyed', ({targetId}) => {
      popupSubmitClaims.delete(targetId);
      const popup = popupAdmissions.get(targetId);
      if (popup) {
        if (popup.denied && !popup.tabId) popup.retired = true;
        popup.resolve(); popup.resolveDestroyed();
      }
      popupAdmissions.delete(targetId);
    });
    await browserSession.send('Target.setDiscoverTargets', {discover:true});
    // One policy owner for every target and every redirect. Layering a
    // context route on this would authorize twice and race submit permits.
    tabs = await BrowserTabs.create({context, runId: params.runId ?? 0, sessionId: params.sessionId ?? 'browser',
      installGuards: async (_context, {isStopping}) => {
        stoppingTabs = isStopping;
        browserSession.on('Fetch.requestPaused', onRequestPaused);
        await browserSession.send('Fetch.enable', {
          patterns: [{ urlPattern: '*', requestStage: 'Request' }],
        });
        await context.routeWebSocket(/^(?:ws|wss):\/\//i, onWebSocket);
        assertOpen();
      },
      preparePage: (nativePage, id) => prepareTab(nativePage, id, params),
      activatePopup: () => userTakeover && humanGestureDepth > 0,
      retainDialogs: interactiveMode,
    });
    assertOpen();
    downloads = await NativeDownloads.open({ session: browserSession,
      nativeDirectory: downloadScratch.directory, directory: nativeOwner.stage,
      locator: `/proc/self/fd/${nativeOwner.stageFd}/.`,
      identity: { dev: String(fstatSync(nativeOwner.stageFd, { bigint: true }).dev),
        ino: String(fstatSync(nativeOwner.stageFd, { bigint: true }).ino) },
      admitFrame: frameId => [...tabOwners.values()].some(state => state.primaryFrameIds.has(frameId)),
      diagnostic: emitDiagnostic, retire: retireDownloadOwner,
    });
    browserSession.on('Browser.downloadWillBegin', event => {
      const owner = [...tabOwners.values()].find(state => state.primaryFrameIds.has(event.frameId));
      downloads.begin(event);
      const receipt = downloads.native.get(event.guid);
      if (owner && receipt?.admitted) nativeDownloadOwners.set(event.guid, {tabId:owner.id,receipt});
    });
    browserSession.on('Browser.downloadProgress', event => downloads.progress(event));
    // Playwright already bounds the initial default download destination via
    // launch.downloadsPath. Our own policy now uses Chromium's native GUID name.
    const target = await browserSession.send('Target.getTargets');
    const contextIds = [...new Set(target.targetInfos.filter(info => info.type === 'page')
      .map(info => info.browserContextId))];
    if (contextIds.length > 1) throw navigationFailure('engine_download_context_ambiguous');
    downloads.browserContextId = contextIds[0];
    await browserSession.send('Browser.setDownloadBehavior', { behavior: 'allowAndName',
      downloadPath: downloadScratch.directory, eventsEnabled: true,
      ...(contextIds[0] ? { browserContextId: contextIds[0] } : {}) });
    stage = 'engine_page';
    initialized = true;
    return { ready: true };
  } catch (error) {
    // The reply stays a bare `browser_engine_unavailable`; stderr names which
    // start-up step failed and whether it ran out of time, so a helper that
    // never becomes ready can be told apart from one that was merely slow.
    const timedOut = error !== null && typeof error === 'object' &&
      error.name === 'TimeoutError';
    emitDiagnostic(`browser_${stage}_${timedOut ? 'timed_out' : 'failed'}`);
    if (stage === 'engine_scratch') {
      if (validSafeToken(error?.reason)) emitDiagnostic(`browser_${error.reason}`);
      else if (Number.isSafeInteger(error?.status)) emitDiagnostic(`browser_scratch_setup_exit_${error.status}`);
      else if (/^[A-Z_]{1,32}$/.test(error?.code ?? '')) emitDiagnostic(`browser_scratch_setup_${error.code.toLowerCase()}`);
    }
    await closeBrowserResources();
    throw new DriverError('browser_engine_unavailable');
  }
}

function retireDownloadOwner() {
  // The directory descriptor pins the exact cgroup. This kills this helper and
  // every Chromium writer; the app's durable owner independently joins actual
  // kernel emptiness before removing published/partial host-stage files.
  const fd = openSync(`/proc/self/fd/${nativeOwner.cgroupFd}/cgroup.kill`,
    fsConstants.O_WRONLY | fsConstants.O_NOFOLLOW);
  try {
    if (writeSync(fd, '1') !== 1) throw new Error('native_retirement_failed');
  } finally { closeSync(fd); }
}

function trackBackground(promise) {
  const task = Promise.resolve(promise).catch(() => undefined);
  backgroundTasks.add(task);
  task.finally(() => backgroundTasks.delete(task));
}

function addFrameTree(frameTree) {
  tabState().primaryFrameIds.add(frameTree.frame.id);
  for (const child of frameTree.childFrames ?? []) addFrameTree(child);
}

async function refreshPrimaryFrames() {
  const { frameTree } = await pageCdpCall('Page.getFrameTree');
  tabState().primaryFrameIds.clear();
  addFrameTree(frameTree);
  tabState().primaryMainFrameId = frameTree.frame.id;
  tabState().primaryDocumentUrl = frameTree.frame.url;
  tabState().primaryDocumentLoaderId = frameTree.frame.loaderId;
  return tabState().primaryMainFrameId;
}

async function onRequestPaused(event) {
  const owner = [...tabOwners.values()].find(state => state.primaryFrameIds.has(event.frameId));
  const task = routeGuardedRequest(event, owner).catch(async () => {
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

function routeGuardedRequest(event, owner) {
  const claim = popupSubmitClaims.get(event.frameId);
  if (claim && event.resourceType === 'Document' && claim.approval.active &&
      claim.owner.approvedSubmit === claim.approval &&
      (!claim.firstDocumentSeen || isSubmitRedirect(claim.approval, event))) {
    claim.firstDocumentSeen = true;
    return tabExecution.run(claim.owner, () => guardRequest(event, claim));
  }
  return owner ? tabExecution.run(owner, () => guardRequest(event)) : guardRequest(event);
}

function navigationOwner() {
  return { frameId: tabState().primaryMainFrameId, url: tabState().primaryDocumentUrl, loaderId: tabState().primaryDocumentLoaderId,
    documentEpoch: tabState().primaryDocumentEpoch, navigationEpoch: tabState().primaryNavigationEpoch };
}

function isCurrentNavigationOwner(owner) {
  return !closing && owner.frameId === tabState().primaryMainFrameId &&
    owner.url === tabState().primaryDocumentUrl && owner.loaderId === tabState().primaryDocumentLoaderId &&
    owner.documentEpoch === tabState().primaryDocumentEpoch &&
    owner.navigationEpoch === tabState().primaryNavigationEpoch;
}

function isEmptyChildNavigation(event, frameTree, owner) {
  // These child documents issue no network request. The main document may
  // already have committed a new loader while this event was queued. Frame
  // membership, rather than the old URL/loader, establishes child ownership.
  // Every subsequent network request still passes the browser-wide Fetch guard.
  return (event.url === 'about:blank' || event.url === 'about:srcdoc') &&
    event.frameId !== owner.frameId && frameTree.frame.id === owner.frameId &&
    frameTreeIds(frameTree).includes(event.frameId);
}

async function blockDisallowedDocumentNavigation(event, owner) {
  if ((event.url === 'about:blank' || event.url === 'about:srcdoc') &&
      event.frameId !== owner.frameId) {
    // Page's attached-frame receipt is authoritative at event delivery. A
    // short-lived iframe can detach while getFrameTree is in flight; losing
    // that later snapshot must not turn its network-free document into a
    // refusal that cancels the parent. Network requests still use Fetch.
    if (tabState().primaryFrameIds.has(event.frameId)) return;
    let frameTree;
    try {
      ({ frameTree } = await tabState().pageSession.send('Page.getFrameTree'));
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
    if (isCurrentNavigationOwner(owner)) await tabState().pageSession?.send('Page.stopLoading');
  } catch {
    // The page may already be closing.
  }
}

async function guardRequest(event, popupClaim) {
  const rawUrl = typeof event.request?.url === 'string' ? event.request.url : '';
  const isDocument = event.resourceType === 'Document';
  const requestTab = tabExecution.getStore();
  const requestOwner = isDocument && event.frameId === requestTab?.primaryMainFrameId
    ? navigationOwner() : undefined;
  const submitApproval = requestTab?.approvedSubmit;
  const authorization = interactiveMode
    ? await cachedRequestAuthorization(rawUrl, isDocument)
    : await requestAuthorization(rawUrl, isDocument);
  let allow = authorization.allow === true && !closing && !stoppingTabs();
  let reason = authorization.reason;
  if (allow && isDocument && !requestTab?.primaryFrameIds.has(event.frameId) &&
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
      } else if (!claimSubmitRequest(submitApproval, event, popupClaim)) {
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
    await browserSession.send('Fetch.continueRequest', { requestId: event.requestId });
    return;
  }
  const blockedReason = validSafeToken(reason) ? reason : 'policy_denied';
  if (isDocument && event.frameId === requestTab?.primaryMainFrameId) {
    if (tabState().blockedPrimaryNavigations.size < 32) {
      tabState().blockedPrimaryNavigations.add(waitForBlockedPrimaryNavigation(event, requestOwner));
    } else {
      // No new authority is admitted while an overfull denied-navigation
      // owner is awaiting trusted cleanup; do not discard earlier receipts.
      tabState().navigationSettlementFailed = true;
      emitDiagnostic('browser_navigation_settlement_failed');
    }
  }
  if (isDocument || blockedReason.startsWith('browser_submit_')) {
    recordNavigationBlock(isDocument ? event.frameId : requestTab?.primaryMainFrameId,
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
  // A refused first document can make Playwright discard its provisional
  // Page without emitting context.page. The native target is still ours.
  const popup = isDocument && popupAdmissions.get(event.frameId);
  if (popup && !popup.tabId) popup.denied = true;
}

async function settleDeniedPopups() {
  if (popupCleanupPending) throw new DriverError('tab_cleanup_pending');
  const pending = [...popupAdmissions.values()].filter(popup => popup.denied && !popup.tabId && !popup.retired);
  await Promise.all(pending.map(async popup => {
    try {
      await boundedInputPageCall(popup.ready, Math.max(1,Math.min(2500,2500-(Date.now()-popup.createdAt))));
    } catch (error) {
      if (!(error instanceof DriverError) || error.code !== 'browser_native_input_unknown') throw error;
      if (popup.tabId || popupAdmissions.get(popup.targetId) !== popup) return;
      // Close only this denied, never-admitted target. Existing tabs retain
      // their blocked-navigation receipt and cannot be retired by this debt.
      try {
        const closed = await boundedInputPageCall(browserSession.send('Target.closeTarget',{targetId:popup.targetId}),1000);
        if (!closed.success && popupAdmissions.get(popup.targetId) === popup) throw new DriverError('tab_cleanup_pending');
        // success acknowledges a close request, not native destruction. Join
        // the original target's actual event before publishing retirement.
        await boundedInputPageCall(popup.destroyed,1000);
      } catch (cleanupError) {
        // Retain the target for Stop; subsequent commands fail closed without
        // repeating the native close or flooding diagnostics with the same debt.
        if (!popupCleanupPending) emitDiagnostic('browser_tab_cleanup_pending');
        popupCleanupPending = true;
        throw new DriverError('tab_cleanup_pending');
      }
      popup.retired = true;
      popup.resolve();
      popupAdmissions.delete(popup.targetId);
    }
  }));
}

function waitForBlockedPrimaryNavigation(event, owner = navigationOwner()) {
  const ownedPage = tabState().page;
  const ownedSession = tabState().pageSession;
  let request = tabState().documentRequests.get(event.networkId);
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
          tabState().primaryMainFrameId === owner.frameId &&
          tabState().primaryNavigationEpoch === owner.navigationEpoch &&
          tabState().primaryDocumentEpoch === owner.documentEpoch + 1) {
        committedEpoch = tabState().primaryDocumentEpoch;
      }
    };
    const onStopped = ({ frameId }) => {
      if (!detached && committedEpoch !== undefined && frameId === event.frameId &&
          tabState().primaryMainFrameId === owner.frameId &&
          tabState().primaryNavigationEpoch === owner.navigationEpoch &&
          tabState().primaryDocumentEpoch === committedEpoch) finish(true);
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

function claimSubmitRequest(approval, event, popupClaim) {
  if (approval !== tabState().approvedSubmit || !approval.active ||
      typeof event.requestId !== 'string' || !event.requestId ||
      (!tabState().primaryFrameIds.has(event.frameId) &&
       !(popupClaim?.owner === tabState() && popupClaim.approval === approval &&
         approval.popupTargetId === event.frameId)) ||
      typeof event.frameId !== 'string' || !event.frameId) return false;
  if (!approval.matched) {
    // The exact target/method/body and host have already passed admission.
    // Claim synchronously before continueRequest: concurrent targets cannot
    // spend the same approval while either transport continuation awaits.
    if (event.redirectedRequestId !== undefined) return false;
    if (approval.permit) tabs.consumePermit(tabState().id, approval.permit,
      {operation:approval.operation,digest:approval.digest});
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
  tabState().navigationBlockSequence += 1;
  const block = { sequence: tabState().navigationBlockSequence, frameId, url, reason };
  if (frameId === tabState().primaryMainFrameId) tabState().lastPrimaryNavigationBlock = block;
  for (const waiter of tabState().navigationBlockWaiters) waiter(block);
}

function navigationBlockAfter(sequence) {
  return tabState().lastPrimaryNavigationBlock?.sequence > sequence
    ? tabState().lastPrimaryNavigationBlock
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
  // Bound readiness, settling and metadata together below the owner deadline.
  return runPageRead(async () => {
    requireNoDialog();
    if (!hasOnlyKeys(params, ['url'])) throw invalidRequest();
    const url = validateHttpUrl(params.url);
    assertOpen();
    const blockStart = tabState().navigationBlockSequence;
    tabState().primaryNavigationEpoch += 1;
    try {
      await tabState().page.goto(url, { waitUntil: 'domcontentloaded', timeout: NAVIGATION_TIMEOUT_MS });
    } catch (error) {
      throw mapNavigationError(error, blockStart);
    }
    requireCurrentRead();
    await waitForNavigationStability();
    requireCurrentRead();
    const blocked = navigationBlockAfter(blockStart);
    if (blocked) throw new DriverError('browser_navigation_blocked', blocked.reason);
    return navigationMetadata();
  },23000);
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
    tabState().page.title(),
    tabState().pageSession.send('Page.getNavigationHistory'),
  ]);
  return {
    url: tabState().page.url(),
    title, active_tab_id: tabs.activeId, tab_count: tabs.list().length,
    hasBack: history.currentIndex > 0 &&
      isHttpProtocol(history.entries[history.currentIndex - 1]?.url),
    hasForward: history.currentIndex >= 0 &&
      history.currentIndex < history.entries.length - 1 &&
      isHttpProtocol(history.entries[history.currentIndex + 1]?.url),
  };
}

async function historyNavigate(params, direction) {
  // Bound readiness, settling and metadata together below the owner deadline.
  return runPageRead(async () => {
    requireNoDialog();
    validateEmptyParams(params);
    assertOpen();
    const history = await tabState().pageSession.send('Page.getNavigationHistory');
    const targetIndex = direction === 'back'
      ? history.currentIndex - 1
      : history.currentIndex + 1;
    const canMove = direction === 'back'
      ? targetIndex >= 0
      : history.currentIndex >= 0 && targetIndex < history.entries.length;
    if (!canMove) return navigationMetadata();
    if (!isHttpProtocol(history.entries[targetIndex]?.url)) return navigationMetadata();
    const blockStart = tabState().navigationBlockSequence;
    tabState().primaryNavigationEpoch += 1;
    try {
      if (direction === 'back') {
        await tabState().page.goBack({ waitUntil: 'domcontentloaded', timeout: NAVIGATION_TIMEOUT_MS });
      } else {
        await tabState().page.goForward({ waitUntil: 'domcontentloaded', timeout: NAVIGATION_TIMEOUT_MS });
      }
    } catch (error) {
      throw mapNavigationError(error, blockStart);
    }
    requireCurrentRead();
    await waitForNavigationStability();
    requireCurrentRead();
    const blocked = navigationBlockAfter(blockStart);
    if (blocked) throw new DriverError('browser_navigation_blocked', blocked.reason);
    return navigationMetadata();
  },23000);
}

async function isolatedBridgeCall(method, argumentSource) {
  assertOpen();
  let mainFrameId;
  try {
    mainFrameId = await refreshPrimaryFrames();
    const { executionContextId } = await pageCdpCall('Page.createIsolatedWorld', {
      frameId: mainFrameId,
      worldName: BRIDGE_WORLD,
    });
    const key = JSON.stringify(bridgeName);
    const expression = `(function(){var b=window[${key}];` +
      `if(!b||b.version!==1||!Object.isFrozen(b)){return null;}` +
      `return b.${method}(${argumentSource});})()`;
    const evaluation = await pageCdpCall('Runtime.evaluate', {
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
  if (frameId === tabState().primaryMainFrameId) return '';
  if (!tabState().frameNames.has(frameId)) tabState().frameNames.set(frameId, `f${++tabState().nextFrameName}`);
  return tabState().frameNames.get(frameId);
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
  const { frameTree } = await pageCdpCall('Page.getFrameTree');
  tabState().primaryMainFrameId = frameTree.frame.id;
  const images = [], seen = new Set();
  for (const frameId of frameTreeIds(frameTree)) {
    try {
      for (const item of await isolatedAgentCall(frameId, 'getImages', {})) {
        if (!seen.has(item.src)) { seen.add(item.src); images.push(item); }
        if (images.length >= 100) return images;
      }
    } catch {
      if (frameId === tabState().primaryMainFrameId) throw new DriverError('browser_page_bridge_unavailable');
    }
  }
  return images;
}

async function annotations(params) {
  validateEmptyParams(params);
  const { frameTree } = await pageCdpCall('Page.getFrameTree');
  tabState().primaryMainFrameId = frameTree.frame.id;
  const boxes = [];
  let main;
  async function visit(tree, origin = {x:0,y:0}, scale = {x:1,y:1}, cached) {
    const frameId = tree.frame.id;
    let result = cached;
    if (!result) {
      try {
        result = await isolatedAgentCall(frameId, 'annotations', {include_frames:false});
      } catch {
        if (frameId === tabState().primaryMainFrameId) throw new DriverError('browser_page_bridge_unavailable');
        return;
      }
    }
    if (frameId === tabState().primaryMainFrameId) main = result;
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
        const owner = await pageCdpCall('DOM.getFrameOwner',
          {frameId:child.frame.id});
        const model = await pageCdpCall('DOM.getBoxModel',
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
  const messages = tabState().consoleMessages.slice();
  const errors = tabState().jsErrors.slice();
  if (params.clear) { tabState().consoleMessages.length = 0; tabState().jsErrors.length = 0; }
  return {console_messages:messages, js_errors:errors,
    total_messages:messages.length, total_errors:errors.length};
}
const AGENT_READY_RETRIES = 12;
const AGENT_READY_DELAY_MS = 200;

async function isolatedAgentCall(frameId, method, input, onDispatch=()=>{}) {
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
      const { executionContextId } = await pageCdpCall('Page.createIsolatedWorld', {
        frameId, worldName:BRIDGE_WORLD,
      });
      if(method==='act')onDispatch();
      evaluated = await pageCdpCall('Runtime.evaluate', {
        expression, contextId:executionContextId, returnByValue:true, awaitPromise:true,
        // Agent actions must not depend on a document's transient activation.
        // Request admission still runs through the browser-wide Fetch guard.
        userGesture:method === 'act',
      });
    } catch {
      evaluated = null; // Frame or context torn down by a navigation.
    }
    requireCurrentRead();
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
  if (!hasOnlyKeys(params, [], ['since','scope_ref','interactive_only','max_chars','offset','continuation'])) throw invalidRequest();
  if (params.since !== undefined && (!Number.isSafeInteger(params.since) || params.since < 0) ||
      params.scope_ref !== undefined && (typeof params.scope_ref !== 'string' || !/^(f[1-9]\d*)?e[1-9]\d*(?:_[A-Za-z0-9_-]{22})?$/.test(params.scope_ref)) ||
      params.interactive_only !== undefined && typeof params.interactive_only !== 'boolean' ||
      params.max_chars !== undefined && (!Number.isSafeInteger(params.max_chars) || params.max_chars < 200 || params.max_chars > 50000) ||
      params.offset !== undefined && (!Number.isSafeInteger(params.offset) || params.offset < 0 || params.offset > 3000)) throw invalidRequest();
}

async function axSnapshot(params) {
  validateAxOptions(params);
  const { frameTree } = await pageCdpCall('Page.getFrameTree');
  tabState().primaryMainFrameId = frameTree.frame.id;
  const ids = frameTreeIds(frameTree);
  if(params.continuation)return continuedAxSnapshot(params,ids);
  const scopePrefix = /^(f[1-9]\d*)/.exec(params.scope_ref ?? '')?.[1];
  let main, mergeLimited = ids.length > 200;
  const mergeDeadline = Date.now() + 5000;
  const allNodes = [], frames = [], scrollRoots = [], texts = [], pending=[];
  for (const frameId of ids.slice(0, 200)) {
    if (Date.now() >= mergeDeadline) { mergeLimited = true; break; }
    const prefix = frameKey(frameId);
    if (scopePrefix && prefix !== scopePrefix) continue;
    const input = { ...params, include_frames:false,
      ...(params.scope_ref ? {scope_ref:params.scope_ref.slice(prefix.length)} : {}),
      ...(prefix ? {offset:0} : {}),
    };
    let snap;
    try {
      snap = await isolatedAgentCall(frameId, 'snapshot', input);
    } catch {
      if (!prefix) throw new DriverError('browser_page_bridge_unavailable');
      frames.push({ref:prefix, origin:'', opaque:true});
      continue;
    }
    if(snap.continuation)pending.push({frameId,prefix,token:snap.continuation});
    tabState().frameDocs.set(prefix, snap.doc);
    if (!prefix) main = snap;
    else frames.push({ref:prefix,origin:new URL(snap.url).origin,opaque:false});
    const remaining = Math.max(0, 3000 - allNodes.length);
    mergeLimited ||= (snap.nodes?.length ?? 0) > remaining;
    for (const node of (snap.nodes ?? []).slice(0, remaining)) allNodes.push(namespaceNode(node,prefix));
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
  const text=texts.join('\n'),maxChars=params.max_chars ?? 12000;
  const chain={main,pending,ids,params:{...params},rest:text.slice(maxChars),sourceRev:main.sourceSnapshotRev || main.rev};
  const continuation=pending.length || chain.rest ? retainSnapshotPage(chain) : null;
  return { ...main, continuation, isContinuation:main.isContinuation && allNodes.length===0,
    scanChunk:main.scanChunk || main.isContinuation && allNodes.length>0, nodes:allNodes, frames:frames.slice(0,200), scrollRoots:scrollRoots.slice(0,200),
    scanLimited:main.scanLimited || mergeLimited || frames.length > 200 || scrollRoots.length > 200,
    text:texts.join('\n').slice(0, params.max_chars ?? 12000),
    truncated:main.truncated || mergeLimited || texts.join('\n').length > (params.max_chars ?? 12000) };
}

function retainSnapshotPage(chain) {
  const scope=`driver:${++tabState().snapshotPageSequence}`;
  const token={doc:chain.main.doc,rev:chain.main.rev,scope,offset:null};
  tabState().snapshotPages.set(scope,{...chain,token});
  while(tabState().snapshotPages.size>5)tabState().snapshotPages.delete(tabState().snapshotPages.keys().next().value);
  return token;
}
async function continuedAxSnapshot(params,ids) {
  const token=params.continuation;
  if(!token || typeof token!=='object')throw invalidRequest();
  const chain=tabState().snapshotPages.get(token.scope);
  if(!chain || !hasOnlyKeys(token,['doc','rev','scope','offset']) || token.doc!==chain.token.doc || token.rev!==chain.token.rev || token.offset!==chain.token.offset || JSON.stringify(chain.ids)!==JSON.stringify(ids) ||
      params.scope_ref!==chain.params.scope_ref || !!params.interactive_only!==!!chain.params.interactive_only)throw invalidRequest('stale_continuation');
  // Verify the main document even when only a child still has unread text.
  const mainDoc=await isolatedAgentCall(ids[0],'documentIdentity',{});
  if(mainDoc.doc!==token.doc)throw invalidRequest('stale_continuation');
  tabState().snapshotPages.delete(token.scope);
  const maxChars=params.max_chars ?? 12000,nodes=[],frames=[],roots=[],pending=[];
  let text=chain.rest,scanChunk=false,pageChanged=false;
  if(!text)for(const entry of chain.pending) {
    const snap=await isolatedAgentCall(entry.frameId,'snapshot',{
      ...chain.params,max_chars:maxChars,offset:0,include_frames:false,continuation:entry.token});
    if(snap.error)throw invalidRequest('stale_continuation');
    scanChunk ||= !snap.isContinuation;pageChanged ||= snap.pageChanged;
    for(const node of snap.nodes || [])if(nodes.length<3000)nodes.push(namespaceNode(node,entry.prefix));
    for(const frame of snap.frames || [])frames.push({...frame,ref:entry.prefix+frame.ref});
    for(const ref of snap.scrollRoots || [])roots.push(entry.prefix+ref);
    if(snap.text)text+=(text?'\n':'')+(entry.prefix?`[frame ${entry.prefix}]\n`:'')+snap.text;
    if(snap.continuation)pending.push({...entry,token:snap.continuation});
    if(!entry.prefix)chain.main=snap;
  } else pending.push(...chain.pending);
  const next={...chain,pending,rest:text.slice(maxChars)};
  const continuation=pending.length || next.rest ? retainSnapshotPage(next) : null;
  return {...chain.main,rev:Math.max(chain.main.rev,mainDoc.rev),sourceSnapshotRev:chain.sourceRev,
    nodes,frames:frames.slice(0,200),scrollRoots:roots.slice(0,200),
    isContinuation:!scanChunk,scanChunk,pageChanged,contentSignal:null,
    text:text.slice(0,maxChars),offset:0,nextOffset:null,truncated:!!continuation,
    continuation,scanLimited:scanChunk || !!pending.length};
}

async function requireObservationDoc(doc) {
  const target=await frameForRef('e1');
  const identity=await isolatedAgentCall(target.frameId,'documentIdentity',{});
  if(identity.doc!==doc)throw invalidRequest('stale_ref');
  if(tabState().observationDoc!==doc){tabState().observationNodes.clear();tabState().observationObjects.clear();tabState().observationDoc=doc;}
}
async function observationTarget(params) {
  if(!hasOnlyKeys(params,['doc','ref']) || typeof params.doc!=='string' || typeof params.ref!=='string')throw invalidRequest();
  await requireObservationDoc(params.doc);
  const target=await frameForRef(params.ref);if(!target)return {};
  const doc=tabState().frameDocs.get(target.prefix);if(!doc)return {};
  const {executionContextId}=await pageCdpCall('Page.createIsolatedWorld',{frameId:target.frameId,worldName:BRIDGE_WORLD});
  const evaluated=await pageCdpCall('Runtime.evaluate',{
    expression:`window[${JSON.stringify(agentName)}].observationTarget(${JSON.stringify({doc,ref:target.localRef})})`,contextId:executionContextId});
  const objectId=evaluated.result?.objectId;if(!objectId)return {};
  try {
    const described=await pageCdpCall('DOM.describeNode',{objectId,depth:0});
    const backendNodeId=described.node?.backendNodeId;
    if(backendNodeId)tabState().observationNodes.set(backendNodeId,params.doc);
    while(tabState().observationNodes.size>3000)tabState().observationNodes.delete(tabState().observationNodes.keys().next().value);
    return {backendNodeId};
  } finally {await pageCdpCall('Runtime.releaseObject',{objectId});}
}
async function observationCdp(params) {
  if(!hasOnlyKeys(params,['doc','method','args']) || !params.args || typeof params.args!=='object')throw invalidRequest();
  await requireObservationDoc(params.doc);
  const {method,args}=params;
  const valid=method==='Accessibility.getFullAXTree' ? hasOnlyKeys(args,[]) :
    method==='DOMSnapshot.captureSnapshot' ? hasOnlyKeys(args,['computedStyles','includePaintOrder','includeDOMRects']) &&
      Array.isArray(args.computedStyles) && args.computedStyles.length===0 && args.includePaintOrder===true && args.includeDOMRects===true :
    method==='DOM.describeNode' ? hasOnlyKeys(args,['backendNodeId','depth','pierce']) && args.depth===1 && args.pierce===true :
    method==='DOM.resolveNode' ? hasOnlyKeys(args,['backendNodeId','objectGroup']) && args.objectGroup===`unbound_observations_${params.doc}` :
    method==='DOMDebugger.getEventListeners' ? hasOnlyKeys(args,['objectId','depth','pierce']) && args.depth===1 && args.pierce===false :
    method==='Runtime.releaseObject' ? hasOnlyKeys(args,['objectId']) : false;
  if(!valid)throw invalidRequest();
  if(['DOM.describeNode','DOM.resolveNode'].includes(method)) {
    if(tabState().observationNodes.get(args.backendNodeId)!==params.doc)throw invalidRequest();
  } else if(['DOMDebugger.getEventListeners','Runtime.releaseObject'].includes(method)) {
    if(!tabState().observationObjects.has(args.objectId))throw invalidRequest();
  }
  if(method==='DOM.resolveNode' && tabState().observationObjects.size>=64)throw invalidRequest('observation_limit');
  const reply=await pageCdpCall(method,args);
  if(method==='DOM.resolveNode' && reply.object?.objectId)tabState().observationObjects.add(reply.object.objectId);
  if(method==='Runtime.releaseObject')tabState().observationObjects.delete(args.objectId);
  if(method==='DOMSnapshot.captureSnapshot')return {documents:reply.documents?.slice(0,20).map(document=>({
    nodes:{backendNodeId:document.nodes?.backendNodeId,contentDocumentIndex:document.nodes?.contentDocumentIndex},
    layout:{nodeIndex:document.layout?.nodeIndex,bounds:document.layout?.bounds,paintOrders:document.layout?.paintOrders},
    scrollOffsetX:document.scrollOffsetX,scrollOffsetY:document.scrollOffsetY,
  }))};
  if(method==='DOM.describeNode') {
    // Only structural facts cross the seam. A registered container may still
    // own secret children, including values stored in HTML attributes.
    const structural=node=>{
      if(!node)return node;
      const safe={};
      for(const key of ['nodeId','parentId','backendNodeId','nodeType','nodeName','localName','childNodeCount','shadowRootType','frameId'])if(node[key]!==undefined)safe[key]=node[key];
      for(const key of ['children','shadowRoots','pseudoElements'])if(Array.isArray(node[key]))safe[key]=node[key].slice(0,3000).map(structural);
      if(node.contentDocument)safe.contentDocument=structural(node.contentDocument);
      return safe;
    };
    return {node:structural(reply.node)};
  }
  if(method==='Accessibility.getFullAXTree') {
    const nodes=(reply.nodes || []).slice(0,3000).map(node=>{
      const safe={};
      for(const key of ['nodeId','ignored','parentId','childIds','backendDOMNodeId','frameId'])if(node[key]!==undefined)safe[key]=node[key];
      for(const key of ['role','name','description'])if(node[key])safe[key]={type:node[key].type,value:node[key].value};
      safe.properties=(node.properties || []).filter(prop=>['checked','selected','expanded','pressed','disabled','required','readonly','invalid','focusable','editable','settable','keyshortcuts'].includes(prop.name))
        .map(prop=>({name:prop.name,value:{type:prop.value?.type,value:prop.value?.value}}));
      return safe;
    });
    const texts=[],slots=[];
    for(const node of nodes)for(const entry of [node.name,node.description,...node.properties.map(prop=>prop.value)]) {
      if(typeof entry?.value==='string'){slots.push(entry);texts.push(entry.value.slice(0,2048));}
    }
    for(let start=0;start<texts.length;start+=64) {
      const safe=await observationSanitize({doc:params.doc,texts:texts.slice(start,start+64)});
      safe.texts.forEach((value,index)=>{slots[start+index].value=value;});
    }
    return {nodes};
  }
  return reply;
}
async function observationSanitize(params) {
  if(!hasOnlyKeys(params,['doc','texts']) || !Array.isArray(params.texts) || params.texts.length>64 || params.texts.some(text=>typeof text!=='string' || text.length>2048))throw invalidRequest();
  await requireObservationDoc(params.doc);
  const {frameTree}=await pageCdpCall('Page.getFrameTree');
  let texts=params.texts;
  for(const frameId of frameTreeIds(frameTree).slice(0,20)) {
    const safe=await isolatedAgentCall(frameId,'sanitizeCdp',{texts});
    if(safe.code!=='OK')throw invalidRequest('invalid_observation');
    texts=safe.texts;
  }
  return {texts};
}

async function frameForRef(ref) {
  const { frameTree } = await pageCdpCall('Page.getFrameTree');
  tabState().primaryMainFrameId = frameTree.frame.id;
  const match = /^(f[1-9]\d*)(e[1-9]\d*(?:_[A-Za-z0-9_-]{22})?)$/.exec(ref);
  if (!match) return {frameId:tabState().primaryMainFrameId, prefix:'', localRef:ref};
  const frameId = frameTreeIds(frameTree).find(id => frameKey(id) === match[1]);
  if (!frameId) return null;
  return {frameId, prefix:match[1], localRef:match[2]};
}

async function composeFramePoint(frameId,point) {
  const {frameTree}=await pageCdpCall('Page.getFrameTree');
  const parents=new Map();
  const visit=(tree)=>{for(const child of tree.childFrames || []){parents.set(child.frame.id,tree.frame.id);visit(child);}};visit(frameTree);
  // CDP box quads use the root document's coordinates. Native input uses
  // viewport coordinates; nested/rotated embeddings need separate qualification.
  if(parents.get(frameId)!==frameTree.frame.id)return null;
  const {backendNodeId}=await pageCdpCall('DOM.getFrameOwner',{frameId});
  const {model}=await pageCdpCall('DOM.getBoxModel',{backendNodeId});
  const box=model?.content;
  if(!box || box.length!==8 || box[1]!==box[3] || box[0]!==box[6])return null;
  if(point.x<0 || point.y<0 || point.x>=box[2]-box[0] || point.y>=box[5]-box[1])return null;
  const {executionContextId}=await pageCdpCall('Page.createIsolatedWorld',{frameId:frameTree.frame.id,worldName:BRIDGE_WORLD});
  const {object}=await pageCdpCall('DOM.resolveNode',{backendNodeId,executionContextId});
  let result;
  try {
    result=await pageCdpCall('Runtime.callFunctionOn',{objectId:object.objectId,
      functionDeclaration:`function(x,y){const r=this.getBoundingClientRect();
        if(getComputedStyle(this).transform!=='none' || Math.abs(r.width-this.offsetWidth)>1 || Math.abs(r.height-this.offsetHeight)>1)return null;
        x+=r.left+this.clientLeft;y+=r.top+this.clientTop;
        let hit=document.elementFromPoint(x,y);for(let i=0;hit?.shadowRoot && i<20;i++){
          const next=hit.shadowRoot.elementFromPoint(x,y);if(!next || next===hit)break;hit=next;}
        return hit===this ? {x,y} : null;}`,
      arguments:[{value:point.x},{value:point.y}],returnByValue:true});
  } finally {await pageCdpCall('Runtime.releaseObject',{objectId:object.objectId});}
  const translated=result.result?.value;if(!translated)return null;
  const {x,y}=translated;
  return {x,y};
}

async function waitForNavigationStability() {
  const deadline = Date.now() + NAVIGATION_TIMEOUT_MS;
  try {
    await tabState().page.waitForLoadState('domcontentloaded', {
      timeout: NAVIGATION_TIMEOUT_MS - 500,
    });
    const remaining = Math.min(6000, deadline - Date.now());
    if (remaining < 400) return false;
    return await tabState().page.evaluate(timeout => new Promise(resolve => {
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

// A navigating renderer can stop both rAF and its own deadline timers.
// Keep this clock in the driver so late page replies cannot hold the queue.
async function boundedInputPageCall(pending, within=6000) {
  let timer;
  try {
    return await Promise.race([pending,new Promise((resolve,reject)=>{
      timer=setTimeout(()=>reject(new DriverError('browser_native_input_unknown')),within);
    })]);
  } finally {clearTimeout(timer);}
}

async function sendNativeInput(session,method,args) {
  if(tabState().nativeCdpPending)throw new DriverError('browser_native_input_unknown');
  const pending=session.send(method,args);tabState().nativeCdpPending=pending;
  const observed=pending.finally(()=>{if(tabState().nativeCdpPending===pending)tabState().nativeCdpPending=undefined;});
  let timer;
  try {
    return await Promise.race([observed,new Promise((resolve,reject)=>{
      timer=setTimeout(()=>reject(new DriverError('browser_native_input_unknown')),5000);
    })]);
  } finally {clearTimeout(timer);}
}

function bindSnapshot(snapshot) {
  const owner = tabState();
  for (const node of snapshot.nodes ?? []) {
    const ref = node.ref;
    const prefix = /^(f[1-9]\d*)e/.exec(ref)?.[1] ?? '';
    const pageId = owner.frameDocs.get(prefix);
    const frameId = prefix ? [...owner.frameNames].find(([,name]) => name === prefix)?.[0] : owner.primaryMainFrameId;
    if (pageId && frameId) owner.references.set(ref, tabs.bindReference(owner.id, {pageId,frameId,ref}));
  }
  while (owner.references.size > 3000) owner.references.delete(owner.references.keys().next().value);
  return {...snapshot,tab_id:owner.id,active_tab_id:tabs.activeId,tab_count:tabs.list().length};
}

// A private channel permit is minted only after the app consumes its user draft.
// Page scripts never see the token, digest or local path.
const uploadPermits = new Map();
async function releaseUploadObject(session,objectId) {
  try {await boundedInputPageCall(session.send('Runtime.releaseObject',{objectId}),1000);}
  catch(error) {
    process.stderr.write(JSON.stringify({event:'browser.upload_cleanup.degraded',stage:'release_object'})+'\n');
  }
}
async function resolveUpload(params, allowedPending) {
  if (!hasOnlyKeys(params,['doc','ref']) || typeof params.doc!=='string' || typeof params.ref!=='string')throw invalidRequest();
  const owner=tabState(),selection=tabs.selectionIdentity;
  if(closing || owner.nativeCdpPending && owner.nativeCdpPending!==allowedPending || params.doc!==owner.frameDocs.get(''))throw invalidRequest('browser_upload_changed');
  const target=await frameForRef(params.ref);
  const reference=owner.references.get(params.ref);
  if(!target || !reference)throw invalidRequest('browser_upload_changed');
  const frameDoc=owner.frameDocs.get(target.prefix);
  tabs.requireReference(owner.id,reference,{pageId:frameDoc,frameId:target.frameId});
  const session=owner.pageSession,epoch=owner.primaryDocumentEpoch;
  const current=()=>!closing && tabs.activeId===owner.id && tabs.selectionIdentity===selection &&
    owner.pageSession===session && owner.primaryDocumentEpoch===epoch && owner.frameDocs.get(target.prefix)===frameDoc;
  const {executionContextId}=await boundedInputPageCall(session.send('Page.createIsolatedWorld',{frameId:target.frameId,worldName:BRIDGE_WORLD}));
  const evaluated=await boundedInputPageCall(session.send('Runtime.evaluate',{
    expression:`window[${JSON.stringify(agentName)}].observationTarget(${JSON.stringify({doc:frameDoc,ref:target.localRef})})`,contextId:executionContextId}));
  const objectId=evaluated.result?.objectId;
  if(!objectId || !current())throw invalidRequest('browser_upload_changed');
  try {
    const described=await boundedInputPageCall(session.send('DOM.describeNode',{objectId,depth:0}));
    const answer=await boundedInputPageCall(session.send('Runtime.callFunctionOn',{
      objectId,functionDeclaration:uploadFactsFunction,returnByValue:true}));
    const facts=answer.result?.value;
    if(!facts || !current())throw invalidRequest('browser_upload_changed');
    const binding={tab:owner.id,selection,doc:params.doc,frame:target.frameId,frame_doc:frameDoc,
      epoch,backend_node:described.node.backendNodeId,...facts};
    return {binding,objectId,current,session};
  } catch(error) {
    await releaseUploadObject(session,objectId);
    throw error;
  }
}
async function inspectUpload(params, allowedPending) {
  const resolved=await resolveUpload(params,allowedPending);
  try {return resolved.binding;}
  finally {await releaseUploadObject(resolved.session,resolved.objectId);}
}
async function mintUploadPermit(params) {
  for(const [token,permit] of uploadPermits) {
    if(permit.expires<Date.now()) {
      for(const chunk of permit.chunks)chunk.fill(0);
      uploadPermits.delete(token);
    }
  }
  if(!hasOnlyKeys(params,['target','file','run']) || !validUploadFile(params.file,false) ||
      !Number.isInteger(params.run) || params.run<=0 || uploadPermits.size>=64)throw invalidRequest();
  const target=await inspectUpload({doc:params.target?.doc,ref:params.target?.ref});
  const {ref,...expected}=params.target;
  if(JSON.stringify(target)!==JSON.stringify(expected) || !acceptsUpload(target.accept,params.file))throw invalidRequest('browser_upload_changed');
  const token=randomBytes(32).toString('hex');
  uploadPermits.set(token,{target:params.target,file:params.file,run:params.run,expires:Date.now()+300000,chunks:[],size:0});
  return {permit:token};
}
function uploadChunk(params) {
  if(!hasOnlyKeys(params,['permit','run','offset','bytes']) || typeof params.bytes!=='string' || params.bytes.length>90000)throw invalidRequest();
  const permit=uploadPermits.get(params.permit);
  if(!permit || permit.expires<Date.now() || permit.run!==params.run || permit.size!==params.offset)throw invalidRequest('browser_upload_changed');
  const chunk=Buffer.from(params.bytes,'base64');
  if(chunk.toString('base64')!==params.bytes || permit.size+chunk.length>permit.file.size)throw invalidRequest();
  permit.chunks.push(chunk);permit.size+=chunk.length;
  return {size:permit.size};
}
async function assignUpload(params) {
  if(!hasOnlyKeys(params,['permit','file','run']) || !validUploadFile(params.file,false))throw invalidRequest();
  const permit=uploadPermits.get(params.permit);
  uploadPermits.delete(params.permit); // Replays fail even when the attempt refuses.
  const refusal={ok:false,code:'UPLOAD_CHANGED',assigned:false};
  if(!permit)return refusal;
  const {bytes,...file}=params.file;
  if(permit.expires<Date.now() || permit.run!==params.run || JSON.stringify(file)!==JSON.stringify(permit.file)) {
    for(const chunk of permit.chunks)chunk.fill(0);
    return refusal;
  }
  const payload=bytes===undefined?Buffer.concat(permit.chunks).toString('base64'):bytes;
  for(const chunk of permit.chunks)chunk.fill(0);
  const {ref,...expected}=permit.target;
  let active=true;
  const owner=tabState(),selection=tabs.selectionIdentity;
  const current=()=>active && !closing && tabs.activeId===owner.id && tabs.selectionIdentity===selection;
  let exact;
  try {
    return await uploadFile({file:{...params.file,bytes:payload},expected,isCurrent:current,deferredDispatch:true,
      inspect:async()=>{
        if(exact)await releaseUploadObject(exact.session,exact.objectId);
        exact=await resolveUpload({doc:expected.doc,ref});return exact.binding;
      },
      assign:async(buffer,onDispatch)=>{
        if(owner.nativeCdpPending)throw new DriverError('browser_native_input_unknown');
        let pending;
        pending=setPlaywrightUpload({page:owner.page,frameId:expected.frame,
          backendNodeId:expected.backend_node,buffer,file,
          onDispatch,
          isCurrent:()=>current() && exact.current(),
          recheck:async()=>JSON.stringify(await inspectUpload({doc:expected.doc,ref},pending))===JSON.stringify(expected)});
        owner.nativeCdpPending=pending;
        try {await boundedInputPageCall(pending,6000);}
        catch(error) {
          // Retire before returning uncertainty/refusal. A delayed identity
          // lookup must never acquire disclosure authority after its deadline.
          active=false;
          throw error;
        }
        finally {pending.then(()=>{if(owner.nativeCdpPending===pending)owner.nativeCdpPending=undefined;},
          ()=>{if(owner.nativeCdpPending===pending)owner.nativeCdpPending=undefined;});}
      },
      settlement:()=>owner.nativeCdpPending,
      readback:async()=>{
        const reply=await boundedInputPageCall(exact.session.send('Runtime.callFunctionOn',{
          objectId:exact.objectId,functionDeclaration:uploadFactsFunction,returnByValue:true}));
        return reply.result?.value?.files;
      }});
  } finally {
    active=false;
    if(exact && !owner.nativeCdpPending)await releaseUploadObject(exact.session,exact.objectId);
  }
}

async function actionWithPopups(work) {
  const owner = tabState();
  // Flush earlier target events before this receipt owns any new popup. The
  // second barrier observes native creation even before Playwright emits page.
  await browserSession.send('Target.getTargets');
  const receipt = new Set();
  owner.popupReceipt = receipt;
  try {
    let result = await work();
    await browserSession.send('Target.getTargets');
    try { await settleDeniedPopups(); }
    catch (error) {
      if (!(error instanceof DriverError) || error.code !== 'tab_cleanup_pending') throw error;
      result = {...result,ok:false,code:'TIMEOUT',detail:'tab_cleanup_pending'};
    }
    try {
      await boundedInputPageCall((async () => {
        await Promise.all([...receipt].map(popup => popup.ready));
        await tabs.settle();
      })(), 2500);
    } catch (error) {
      if (!(error instanceof DriverError) || error.code !== 'browser_native_input_unknown') throw error;
      result = {...result,ok:false,code:'TIMEOUT'};
    }
    if ([...receipt].some(popup => popup.retired)) result = {...result,ok:false,code:'TIMEOUT'};
    const current = new Set(tabs.list().map(tab => tab.id));
    return {...result,new_tab_ids:[...receipt].map(popup => popup.tabId).filter(id => current.has(id)),
      active_tab_id:tabs.activeId,tab_count:current.size};
  } finally {
    owner.popupReceipt = undefined;
  }
}

async function axAct(params) {
  if(tabState().nativeCdpPending)return {ok:false,code:'TIMEOUT',input:'native',beforeRev:0,afterRev:0,url:tabState().page.url(),navigated:false,changedRefs:[]};
  if (!hasOnlyKeys(params, ['doc','action'],
      ['ref','expect','text','key','values','checked','direction','amount','submit','clear','blur','page','mode','approvedSubmit'])) throw invalidRequest();
  if (typeof params.doc !== 'string' || params.ref !== undefined && typeof params.ref !== 'string' ||
      typeof params.action !== 'string' || JSON.stringify(params).length > 100000) throw invalidRequest();
  const target = await frameForRef(params.ref || 'e1');
  if (!target) return {ok:false,code:'FRAME_UNAVAILABLE',detail:null,
    beforeRev:0,afterRev:0,url:tabState().page.url(),navigated:false,changedRefs:[]};
  if(params.doc!==tabState().frameDocs.get(''))return {ok:false,code:'STALE_REF',beforeRev:0,afterRev:0,url:tabState().page.url(),navigated:false,changedRefs:[]};
  if (params.ref) {
    const reference = tabState().references.get(params.ref);
    if (!reference) return {ok:false,code:'STALE_REF',beforeRev:0,afterRev:0,url:tabState().page.url(),navigated:false,changedRefs:[]};
    try { tabs.requireReference(tabState().id, reference, {pageId:tabState().frameDocs.get(target.prefix),frameId:target.frameId}); }
    catch (error) { if (!(error instanceof TabError)) throw error; return {ok:false,code:'STALE_REF',beforeRev:0,afterRev:0,url:tabState().page.url(),navigated:false,changedRefs:[]}; }
  }
  const approval = params.approvedSubmit;
  if (approval !== undefined &&
      (!hasOnlyKeys(approval,['url','method','enctype','digest']) ||
       !HTTP_URL.test(approval.url) || approval.url.length > 2048 ||
       approval.method !== 'post' ||
       !['application/x-www-form-urlencoded','multipart/form-data'].includes(approval.enctype) ||
       !/^[a-f0-9]{64}$/.test(approval.digest))) throw invalidRequest();
  if (approval) {
    const reference = tabState().references.get(params.ref);
    if (!reference) throw new TabError('tab_stale_reference');
    tabState().approvedSubmit = {...approval,matched:false,active:true,
      permit:tabs.mintPermit(reference, {operation:params.action,digest:approval.digest}),operation:params.action};
  }
  const {approvedSubmit:unusedApproval,...publicParams} = params;
  const input = { ...publicParams,
    ...(params.ref ? {ref:target.localRef} : {}),
    doc:tabState().frameDocs.get(target.prefix) ?? params.doc };
  if(target.prefix) {
    const {backendNodeId}=await pageCdpCall('DOM.getFrameOwner',{frameId:target.frameId});
    await pageCdpCall('DOM.scrollIntoViewIfNeeded',{backendNodeId});
  }
  const beforeUrl = tabState().page.url();
  const blockStart = tabState().navigationBlockSequence;
  let popupEvent;
  if (params.action === 'click') {
    const effect = await isolatedAgentCall(target.frameId,'classifyEffect',
      {ref:target.localRef,action:'click'});
    if (effect?.popup) popupEvent = tabState().page.waitForEvent('popup',{timeout:2500})
      .catch(() => null);
  }
  // A click can destroy its isolated context when navigation is requested,
  // before the new URL commits. Observe that request before executing once;
  // reconciliation must wait for its outcome rather than replay the action.
  // A 100 ms tail catches delayed activation requests without taxing focus/hover.
  const tail=['click','check','select'].includes(input.action) || input.action==='press' && input.key==='Enter' ? 100 : 0;
  const possibleNavigation = waitForPossibleNavigation(blockStart,tail);
  const actionSession=tabState().pageSession;
  const actionPage=tabState().page;
  const actionEpoch=tabState().primaryDocumentEpoch;
  let objectId,inputDelivered=false,inputInterrupted=false,actionActive=true;
  const call=(method,args)=>boundedInputPageCall(isolatedAgentCall(target.frameId,method,args,()=>{inputDelivered=true;}));
  const evaluated = ['click','check','hover','fill','type','press','select'].includes(input.action) ?
    nativeAction({input,call,onInputDelivered:()=>{inputDelivered=true;},onInputInterrupted:()=>{inputInterrupted=true;},
      validateFrame:async point=>!target.prefix || !!await boundedInputPageCall(composeFramePoint(target.frameId,point)),
      isCurrent:()=>actionActive && !closing && tabState().page===actionPage && tabState().pageSession===actionSession && tabState().primaryDocumentEpoch===actionEpoch,
      send:async(method,args)=>{
        if(target.prefix && method==='Input.dispatchMouseEvent') {
          const composed=await boundedInputPageCall(composeFramePoint(target.frameId,args));
          if(!composed)throw new DriverError('frame_unavailable');
          args={...args,...composed};
        }
        return sendNativeInput(actionSession,method,args);
      },
      targetObject:async owner=>{
        const {executionContextId}=await boundedInputPageCall(actionSession.send('Page.createIsolatedWorld',{frameId:target.frameId,worldName:BRIDGE_WORLD}));
        const evaluated=await boundedInputPageCall(actionSession.send('Runtime.evaluate',{
          expression:`window[${JSON.stringify(agentName)}].inputTarget(${JSON.stringify(owner)})`,contextId:executionContextId}));
        objectId=evaluated.result?.objectId;
        return objectId;
      },
    }).finally(async()=>{if(objectId)await boundedInputPageCall(actionSession.send('Runtime.releaseObject',{objectId}),1000).catch(()=>{process.stderr.write('browser_input_object_cleanup_failed\n');});}) :
    call('act', input);
  let cancelDialogWait;
  const dialogOpened = new Promise(resolve => {
    const waiter = () => resolve(null);
    tabState().dialogWaiters.add(waiter);
    cancelDialogWait = () => tabState().dialogWaiters.delete(waiter);
    if (tabs.pendingDialog(tabState().id)) waiter();
  });
  try {
    let answer;
    try {
      answer = await boundedInputPageCall(Promise.race([evaluated, dialogOpened]),15000);
    } catch (error) {
      if (popupEvent) await popupEvent;

      const blocked = navigationBlockAfter(blockStart);
      if (blocked?.reason?.startsWith('browser_submit_')) {
        throw new DriverError(blocked.reason);
      }
      if (approval && !tabState().approvedSubmit?.matched) {
        throw new DriverError('browser_submit_payload_unverifiable');
      }
      const navigation = await possibleNavigation.result;
      if (navigation.type === 'blocked') {
        throw new DriverError(navigation.block.reason.startsWith('browser_submit_')
          ? navigation.block.reason : 'browser_navigation_blocked');
      }
      if (navigation.type === 'timeout') return {ok:false,code:'TIMEOUT',
        detail:null,beforeRev:0,afterRev:0,url:tabState().page.url(),navigated:false,changedRefs:[]};
      if (navigation.type === 'failed') throw navigationFailure();
      if (inputDelivered && (navigation.type === 'navigated' || tabState().page.url() !== beforeUrl)) {
        if (!await boundedInputPageCall(waitForNavigationStability(),NAVIGATION_TIMEOUT_MS)) return {ok:false,code:'TIMEOUT',
          detail:null,beforeRev:0,afterRev:0,url:tabState().page.url(),navigated:true,changedRefs:[]};
        return {ok:true,code:'OK',detail:null,beforeRev:0,afterRev:0,
          url:tabState().page.url(),navigated:true,changedRefs:[]};
      }
      throw error;
    }
    if (answer === null) return {ok:false,code:'NEEDS_USER',detail:'dialog_pending',
      beforeRev:0,afterRev:0,url:tabState().page.url(),navigated:false,changedRefs:[]};
    if (popupEvent) await popupEvent;

    if(answer?.code==='TIMEOUT' && inputDelivered && inputInterrupted) {
      const navigation=await possibleNavigation.result;
      if((navigation.type==='navigated' || tabState().page.url()!==beforeUrl) && await boundedInputPageCall(waitForNavigationStability(),NAVIGATION_TIMEOUT_MS))answer={...answer,ok:true,code:'OK',navigated:true};
    }
    const blocked = navigationBlockAfter(blockStart);
    if (blocked?.reason?.startsWith('browser_submit_')) {
      throw new DriverError(blocked.reason);
    }
    if(answer.code==='OK') {
      const navigation=await possibleNavigation.result;
      if(navigation.type==='timeout')return {...answer,ok:false,code:'TIMEOUT'};
      if(navigation.type==='blocked')throw new DriverError(navigation.block.reason);
      if(navigation.type==='failed')throw navigationFailure();
    }
    // The native input acknowledgement can precede the guarded request. Join
    // the existing navigation receipt before judging its one-use approval.
    if (approval && !tabState().approvedSubmit?.matched) {
      throw new DriverError('browser_submit_payload_unverifiable');
    }
    if (tabState().page.url() !== beforeUrl && !await boundedInputPageCall(waitForNavigationStability(),NAVIGATION_TIMEOUT_MS)) {
      return {ok:false,code:'TIMEOUT',detail:null,beforeRev:answer.beforeRev,
        afterRev:answer.afterRev,url:tabState().page.url(),navigated:true,changedRefs:[]};
    }
    return { ...answer, url:tabState().page.url(), navigated:tabState().page.url() !== beforeUrl,
      changedRefs:(answer.changedRefs ?? []).map(ref => target.prefix + ref) };
  } finally {
    actionActive=false;
    possibleNavigation.dispose();
    cancelDialogWait();
    if (tabState().approvedSubmit) {
      tabState().approvedSubmit.active = false;
      popupSubmitClaims.delete(tabState().approvedSubmit.popupTargetId);
    }
    tabState().approvedSubmit = undefined;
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
    {frameId:tabState().primaryMainFrameId,prefix:'',localRef:undefined};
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

function requireNoDialog() {
  if (tabs.pendingDialog(tabState().id)) throw new DriverError('dialog_pending');
}
function dialogState(params) {
  if (!hasOnlyKeys(params,[],['tab_id']) || params.tab_id !== undefined && typeof params.tab_id !== 'string') throw invalidRequest();
  const id = params.tab_id ?? tabState().id;
  const state = tabs.pendingDialog(id);
  const owner = tabOwners.get(id);
  return state ? {pending:true, tab_id:state.tabId, dialog_id:state.id, page_epoch:state.pageEpoch,
    page_id:owner.frameDocs.get('') ?? `native_${state.tabId}_${state.pageEpoch}`,
    type:state.type, message:state.message, unknown:state.unknown} : {pending:false};
}
async function answerDialog(params) {
  if (!hasOnlyKeys(params,['accept','tab_id','page_id','dialog_id'],['promptText']) ||
      typeof params.accept !== 'boolean' || typeof params.dialog_id !== 'string' ||
      params.promptText !== undefined && (typeof params.promptText !== 'string' || params.promptText.length > 1000)) throw invalidRequest();
  const owner = tabOwners.get(params.tab_id);
  if (!owner || (owner.frameDocs.get('') ?? `native_${params.tab_id}_${tabs.pendingDialog(params.tab_id)?.pageEpoch}`) !== params.page_id) throw new TabError('tab_stale_dialog');
  return tabs.answerDialog(params.tab_id, params.dialog_id, {accept:params.accept, promptText:params.promptText});
}
async function tabCommand(method, params) {
  await tabs.settle();
  let opened;
  if (method === 'tabsList') validateEmptyParams(params);
  else if (method === 'tabsOpen') {
    if (!hasOnlyKeys(params,['url'],['activate']) || params.activate !== undefined && typeof params.activate !== 'boolean') throw invalidRequest();
    opened = await tabs.open({url:validateHttpUrl(params.url),activate:params.activate ?? true});
  } else {
    if (!hasOnlyKeys(params,['tab_id']) || typeof params.tab_id !== 'string' || params.tab_id.length > 128) throw invalidRequest();
    if (method === 'tabsSwitch') tabs.switchTo(params.tab_id);
    else await tabs.close(params.tab_id);
  }
  return {tabs:tabs.list(),active_tab_id:tabs.activeId,new_tab_ids:opened ? [opened.id] : [],
    platform_limits:[],tab_changed:method !== 'tabsList'};
}
async function reload(params) {
  requireNoDialog();
  validateEmptyParams(params);
  tabState().primaryNavigationEpoch += 1;
  await tabState().page.reload({waitUntil:'domcontentloaded',timeout:NAVIGATION_TIMEOUT_MS});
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
  if (approval) tabState().approvedSubmit = { ...approval, matched: false, active: true };
  const blockStart = tabState().navigationBlockSequence;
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
        await tabState().page.waitForLoadState('load', { timeout: NAVIGATION_TIMEOUT_MS });
      } catch (error) {
        throw mapNavigationError(error, blockStart);
      }
    }
    const blocked = navigationBlockAfter(blockStart);
    if (blocked) {
      if (blocked.reason.startsWith('browser_submit_')) throw new DriverError(blocked.reason);
      throw new DriverError('browser_navigation_blocked', blocked.reason);
    }
    if (approval && !tabState().approvedSubmit?.matched) {
      throw new DriverError('browser_submit_payload_unverifiable');
    }
    return navigationMetadata();
  } finally {
    if (tabState().approvedSubmit) {
      tabState().approvedSubmit.active = false;
      popupSubmitClaims.delete(tabState().approvedSubmit.popupTargetId);
    }
    tabState().approvedSubmit = undefined;
    possibleNavigation.dispose();
  }
}

function waitForPossibleNavigation(blockStart, tail=ACTIVATION_SETTLE_MS) {
  const watchedPage = tabState().page;
  const watchedSession = tabState().pageSession;
  let dispose,observeEnd;
  const result = new Promise((resolve) => {
    let settled = false;
    let started = false,graceTimer;
    const began=Date.now();
    const finish = (value) => {
      if (settled) return;
      settled = true;
      clearTimeout(graceTimer);
      clearTimeout(deadline);
      watchedPage.off('framenavigated', onFrameNavigated);
      watchedPage.off('requestfailed', onRequestFailed);
      watchedSession.off('Page.frameRequestedNavigation', onRequestedNavigation);
      tabState().navigationBlockWaiters.delete(onBlock);
      resolve(value);
    };
    const onRequestedNavigation = (event) => {
      if (event.frameId === tabState().primaryMainFrameId) started = true;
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
      if (block.sequence > blockStart && block.frameId === tabState().primaryMainFrameId) {
        finish({ type: 'blocked', block });
      }
    };
    watchedPage.on('framenavigated', onFrameNavigated);
    watchedPage.on('requestfailed', onRequestFailed);
    watchedSession.on('Page.frameRequestedNavigation', onRequestedNavigation);
    tabState().navigationBlockWaiters.add(onBlock);
    // Stay subscribed through the action. Decide only once its result is read.
    observeEnd=()=>{
      if(!started && !settled && !graceTimer)graceTimer=setTimeout(()=>{
        if(!started)finish({type:'none'});
      },Math.max(0,tail-(Date.now()-began)));
    };
    const deadline = setTimeout(() => finish({ type: 'timeout' }), NAVIGATION_TIMEOUT_MS);
    dispose = () => finish({ type: 'none' });
  });
  return { get result(){observeEnd();return result;}, dispose };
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
    image = await tabState().page.screenshot({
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
      const frame = await pageCdpCall('Page.captureScreenshot', {
        format: 'jpeg', quality, captureBeyondViewport: false,
        clip: { x: 0, y: 0, width: 1280, height: 900, scale },
      });
      if (Buffer.byteLength(frame.data, 'base64') <= 60 * 1024) return frame.data;
    }
  }
  return null;
}

async function humanInput(receipt, action) {
  const before = new Set(tabs.list().map(tab => tab.id));
  let timer;
  let onPopup;
  const popupObserved = new Promise(resolve => {
    onPopup = () => resolve();
    context.on('page', onPopup);
    timer = setTimeout(resolve, ACTIVATION_SETTLE_MS);
  });
  humanGestureDepth++;
  try {
    await action();
    await popupObserved;
    await tabs.settle();
    const selected = tabOwners.get(tabs.activeId);
    const metadata = await tabExecution.run(selected, () => navigationMetadata());
    if (liveAttached && !closing) await enqueueOutput({event:'live_navigated', ...metadata});
    return {[receipt]:true, ...metadata,
      new_tab_ids:tabs.list().filter(tab => !before.has(tab.id)).map(tab => tab.id)};
  } finally {
    humanGestureDepth--; clearTimeout(timer); context.off('page', onPopup);
  }
}

async function userClick(params) {
  if (!hasOnlyKeys(params, ['x', 'y']) ||
      !Number.isFinite(params.x) || !Number.isFinite(params.y) ||
      params.x < 0 || params.x > 1280 || params.y < 0 || params.y > 900) {
    throw invalidRequest();
  }
  return humanInput('clicked', () => tabState().page.mouse.click(params.x, params.y));
}

async function userScroll(params) {
  if (!hasOnlyKeys(params, ['dx', 'dy']) ||
      !Number.isFinite(params.dx) || !Number.isFinite(params.dy) ||
      Math.abs(params.dx) > 10000 || Math.abs(params.dy) > 10000) {
    throw invalidRequest();
  }
  await tabState().page.mouse.wheel(params.dx, params.dy);
  return { scrolled: true };
}

async function userType(params) {
  if (!hasOnlyKeys(params, ['text']) || typeof params.text !== 'string' ||
      params.text.length > 4000) throw invalidRequest();
  await tabState().page.keyboard.insertText(params.text);
  return { typed: true };
}

async function userKey(params) {
  if (!hasOnlyKeys(params, ['key']) || typeof params.key !== 'string' ||
      params.key.length > 40) throw invalidRequest();
  return humanInput('pressed', () => tabState().page.keyboard.press(params.key));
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
  if (downloads.tasks.size) {
    await withTimeout(Promise.allSettled([...downloads.tasks]), 500);
  }
  const result = downloads.take().map(file => {
    const owner = [...nativeDownloadOwners.values()].find(entry =>
      entry.receipt.copy && file.path === join(downloads.directory, entry.receipt.copy.id));
    if (!owner) throw new DriverError('tab_wrong_owner');
    return {...file,tab_id:owner.tabId};
  });
  for (const [guid,owner] of nativeDownloadOwners) {
    if (!downloads.native.has(guid) && (!owner.receipt.copy || !downloads.files.has(owner.receipt.copy.id))) {
      nativeDownloadOwners.delete(guid);
    }
  }
  return result;
}

async function acknowledgeDownload(params) {
  if (!hasOnlyKeys(params, ['path']) || typeof params.path !== 'string') throw invalidRequest();
  const entry = [...nativeDownloadOwners].find(([,owner]) =>
    owner.receipt.copy && params.path === join(downloads.directory,owner.receipt.copy.id));
  if (!entry) throw new DriverError('tab_wrong_owner');
  const result = await downloads.acknowledge(params.path);
  nativeDownloadOwners.delete(entry[0]);
  return result;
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
  for(const permit of uploadPermits.values())for(const chunk of permit.chunks)chunk.fill(0);
  uploadPermits.clear();
  resolvePendingAuthorizations('closed');
  if (tabs) {
    try { await tabs.closeAll(); } catch (error) { emitDiagnostic('browser_tab_cleanup_pending'); }
  }
  const actions = [];
  if (context) actions.push(context.close().catch(() => undefined));

  if (browser) actions.push(browser.close().catch(() => undefined));
  await withTimeout(Promise.allSettled(actions), SHUTDOWN_TIMEOUT_MS);
  await withTimeout(Promise.allSettled([...networkTasks, ...backgroundTasks]), 500);
  if (downloads) {
    // An unresolved native terminal or FD close remains cleanup debt. Never
    // recursively remove host stage while a timed-out native writer may live.
    await downloads.close();
    nativeDownloadOwners.clear();
    downloads = undefined;
  }
  context = undefined;
  tabOwners.clear(); nativeTabOwners.clear();
  browserSession = undefined;
  popupAdmissions.clear();
  popupCleanupPending = false;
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

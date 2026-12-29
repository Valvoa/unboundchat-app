import { randomUUID } from 'node:crypto';

const guardedFactory = Symbol('guarded tab factory');

// Tab ownership idea: ../../assets/agent_skills/NOTICE.md,
// Copyright (c) 2024 Gregor Zunic. Our guards/approvals remain independent.
export class TabError extends Error {
  constructor(code) { super(code); this.code = code; }
}
export class TabCleanupError extends TabError {
  constructor(failures) { super('tab_cleanup_pending'); this.failures = new Map(failures); }
}

async function within(task, milliseconds, code = 'tab_close_timed_out') {
  let timer;
  try {
    return await Promise.race([task, new Promise((resolve, reject) => {
      timer = setTimeout(() => reject(new TabError(code)), milliseconds);
    })]);
  } finally { clearTimeout(timer); }
}

/** One exclusive run-owned BrowserContext. The installer must await the
 * browser-wide Fetch/URL/DNS/WebSocket guard, and consult isStopping for every
 * admission. page.on('popup') and page.route are too late for request one.
 * The context owner retains the guard until the actual context is retired.
 */
export class BrowserTabs {
  #tabs = new Map();
  #byPage = new Map();
  #ready = new WeakMap();
  #tasks = new Set();
  #creating = new Map();
  #faults = [];
  #activeId;
  #selectionIdentity = 0;
  #order = 0;
  #stopping = false;
  #opening = 0;
  #context;
  #maxTabs;
  #closeWithinMs;
  #runId;
  #sessionId;
  #preparePage;
  #activatePopup;
  #retainDialogs;

  constructor({ context, runId, sessionId, maxTabs = 8, closeWithinMs = 5000, preparePage, activatePopup, retainDialogs = true }, factory) {
    if (factory !== guardedFactory) throw new TabError('tab_guard_required');
    if (!Number.isInteger(maxTabs) || maxTabs < 1 || maxTabs > 32 ||
        !Number.isFinite(closeWithinMs) || closeWithinMs <= 0) throw new TypeError('tab_bounds');
    this.#context = context;
    this.#maxTabs = maxTabs;
    this.#closeWithinMs = closeWithinMs;
    this.#runId = runId;
    this.#sessionId = sessionId;
    this.#preparePage = preparePage;
    this.#activatePopup = activatePopup;
    this.#retainDialogs = retainDialogs;
  }

  static async create(options) {
    const tabs = new BrowserTabs(options, guardedFactory);
    if (typeof options.installGuards !== 'function') throw new TypeError('tab_guard_required');
    if (options.context.pages().some(page => page.url() !== 'about:blank')) {
      throw new TabError('tab_guard_installed_too_late');
    }
    await options.installGuards(options.context, { isStopping: () => tabs.#stopping });
    options.context.on('page', page => tabs.#track(tabs.#admit(page)));
    await Promise.all(options.context.pages().map(page => tabs.#admit(page)));
    return tabs;
  }

  get selectionIdentity() { return this.#selectionIdentity; }
  get activeId() { return this.#activeId; }
  get activePage() { return this.#tabs.get(this.#activeId)?.page; }
  get cleanupDebt() {
    return new Map([...this.#tabs].filter(([, tab]) => tab.retiring)
      .map(([id, tab]) => [id, tab.page]));
  }
  get pendingOpenIds() { return [...this.#creating.keys()]; }
  drainFaults() { return this.#faults.splice(0); }
  list() { return [...this.#tabs.values()].filter(tab => !tab.retiring).map(tab => this.#record(tab)); }
  pageFor(id) { return this.#require(id).page; }

  requireCapacity() {
    if (this.#stopping) throw new TabError('tab_retired');
    if (this.#tabs.size + this.#opening >= this.#maxTabs) throw new TabError('tab_limit');
  }

  async open({ url = 'about:blank', activate = true } = {}) {
    this.requireCapacity();
    const owner = randomUUID();
    this.#opening++;
    const created = this.#context.newPage();
    this.#creating.set(owner, created);
    let page;
    try { page = await created; }
    finally { this.#opening--; this.#creating.delete(owner); }
    await this.#admit(page);
    const id = this.#byPage.get(page);
    try {
      this.#require(id);
      if (url !== 'about:blank') await page.goto(url, { waitUntil: 'domcontentloaded' });
      this.#require(id);
      if (activate) this.switchTo(id);
      return this.#record(this.#require(id));
    } catch (error) {
      if (this.#tabs.has(id)) {
        try { await this.close(id); }
        catch (cleanupError) { throw new TabCleanupError([[id, { error, cleanupError }]]); }
      }
      throw error;
    }
  }

  switchTo(id) {
    const tab = this.#require(id);
    if (this.#activeId !== id) {
      this.#revoke(this.#tabs.get(this.#activeId));
      this.#revoke(tab);
      this.#activeId = id;
      this.#selectionIdentity += 1;
    }
    return this.#record(tab);
  }

  bindReference(id, { pageId, frameId, ref }) {
    const tab = this.#require(id);
    if (id !== this.#activeId) throw new TabError('tab_inactive');
    const key = JSON.stringify([pageId, frameId, ref]);
    if (tab.refs.has(key)) {
      const existing = tab.refs.get(key);
      tab.refs.delete(key); tab.refs.set(key, existing);
      return existing;
    }
    if (tab.refs.size >= 3000) tab.refs.delete(tab.refs.keys().next().value);
    const reference = Object.freeze({ tabId: id, pageId, frameId, ref, epoch: tab.epoch });
    tab.refs.set(key, reference);
    return reference;
  }
  requireReference(id, reference, { pageId = reference.pageId, frameId = reference.frameId } = {}) {
    const tab = this.#require(id);
    if (reference.tabId !== id || reference.frameId !== frameId) throw new TabError('tab_wrong_owner');
    if (this.#activeId !== id || tab.refs.get(JSON.stringify([
        reference.pageId, reference.frameId, reference.ref])) !== reference || reference.epoch !== tab.epoch ||
        reference.pageId !== pageId) throw new TabError('tab_stale_reference');
  }
  mintPermit(reference, { operation, digest }) {
    this.requireReference(reference.tabId, reference);
    const tab = this.#require(reference.tabId);
    if (tab.permits.size >= 32) tab.permits.delete(tab.permits.values().next().value);
    const permit = Object.freeze({ reference, operation, digest });
    tab.permits.add(permit);
    return permit;
  }
  consumePermit(id, permit, { operation, digest }) {
    this.requireReference(id, permit.reference);
    const tab = this.#require(id);
    if (permit.operation !== operation || permit.digest !== digest ||
        !tab.permits.delete(permit)) throw new TabError('tab_permit_mismatch');
  }

  pendingDialog(id) {
    const pending = this.#require(id).dialog;
    return pending ? { id: pending.id, tabId: id, pageEpoch: pending.epoch,
      type: pending.native.type(), message: pending.message, unknown: pending.unknown } : undefined;
  }
  async answerDialog(id, dialogId, { accept, promptText = '', pageEpoch } = {}) {
    const tab = this.#require(id);
    const pending = tab.dialog;
    if (!pending || pending.id !== dialogId) {
      const foreign = [...this.#tabs.values()].some(other => other !== tab && other.dialog?.id === dialogId);
      throw new TabError(foreign ? 'tab_wrong_owner' : 'tab_stale_dialog');
    }
    if (pending.answering || pending.unknown || pending.epoch !== tab.epoch ||
        (pageEpoch !== undefined && pageEpoch !== pending.epoch)) throw new TabError('tab_stale_dialog');
    if (typeof accept !== 'boolean') throw new TabError('tab_dialog_answer_required');
    pending.answering = true;
    const operation = Promise.resolve().then(() => accept
      ? pending.native.accept(promptText) : pending.native.dismiss()).then(() => {
      if (tab.dialog === pending) tab.dialog = undefined;
      this.#require(id);
      return { answered: true, pageNavigated: pending.epoch !== tab.epoch };
    });
    try { return await within(operation, this.#closeWithinMs, 'tab_dialog_timed_out'); }
    catch (error) { pending.unknown = true; throw error; }
  }
  // Notify only after the owner's exact native auto-dismiss settles.
  dialogClosedExternally(id, dialogId) {
    const tab = this.#require(id);
    if (tab.dialog?.id !== dialogId) return false;
    tab.dialog = undefined;
    return true;
  }
  console(id) { return [...this.#require(id).console]; }
  takeDownloads(id) {
    const tab = this.#require(id);
    const downloads = [...tab.downloads].filter(download => !tab.announced.has(download));
    for (const download of downloads) tab.announced.add(download);
    return downloads;
  }
  requireDownload(id, download) {
    if (!this.#require(id).downloads.has(download)) throw new TabError('tab_wrong_owner');
  }
  acknowledgeDownload(id, download) {
    this.requireDownload(id, download);
    const tab = this.#require(id);
    tab.downloads.delete(download);
    tab.announced.delete(download);
  }

  async close(id) {
    const tab = this.#tabs.get(id);
    if (!tab) throw new TabError('tab_unknown');
    this.#retire(tab);
    if (!tab.closeTask) {
      const operation = Promise.resolve().then(() => tab.page.close({ runBeforeUnload: false }));
      tab.closeTask = operation.then(() => this.#forget(tab)).finally(() => { tab.closeTask = undefined; });
    }
    await within(tab.closeTask, this.#closeWithinMs);
  }
  async closeAll() {
    this.#stopping = true;
    this.#activeId = undefined;
    for (const tab of this.#tabs.values()) this.#retire(tab);
    const failures = new Map();
    await Promise.all([...this.#creating].map(async ([id, task]) => {
      try { await within(task, this.#closeWithinMs); }
      catch (error) { failures.set(id, error); }
    }));
    await Promise.all([...this.#tabs.keys()].map(async id => {
      try { await this.close(id); }
      catch (error) { failures.set(id, error); }
    }));
    if (failures.size) throw new TabCleanupError(failures);
  }
  async settle() { while (this.#tasks.size) await Promise.all([...this.#tasks]); }

  #admit(page) {
    if (this.#ready.has(page)) return this.#ready.get(page);
    const id = randomUUID();
    const tab = { id, page, order: this.#order++, epoch: 0, retiring: false,
      refs: new Map(), permits: new Set(), console: [], downloads: new Set(), announced: new Set() };
    const excess = this.#tabs.size >= this.#maxTabs;
    this.#tabs.set(id, tab);
    this.#byPage.set(page, id);
    const ring = (list, value) => { if (list.length === 100) list.shift(); list.push(value); };
    const handlers = {
      close: () => this.#forget(tab),
      console: message => ring(tab.console, { type: message.type(), text: message.text().slice(0, 1000) }),
      pageerror: error => ring(tab.console, { type: 'error', text: String(error.message).slice(0, 1000) }),
      download: download => {
        if (tab.downloads.size >= 32) {
          this.#fault(new TabError('tab_buffer_limit'));
          this.#track(Promise.resolve().then(() => download.cancel()));
          return;
        }
        tab.downloads.add(download);
      },
      // Registration prevents Playwright's default automatic dismissal. No
      // timeout, switch or unrelated tab may answer this dialog.
      dialog: native => {
        if (!this.#retainDialogs) {
          // Read-only browsing has no dialog tool. Always dismiss, never accept.
          this.#track(Promise.resolve().then(() => native.dismiss()));
          return;
        }
        // A native page has one modal. A new event supersedes a cancelled or
        // externally dismissed record; never answer the replacement implicitly.
        tab.dialog = { id: randomUUID(), native, epoch: tab.epoch, answering: false,
          unknown: false, message: native.message().slice(0, 500) };
      },
    };
    tab.handlers = handlers;
    for (const [event, handler] of Object.entries(handlers)) page.on(event, handler);
    const ready = (async () => {
      try {
        // Playwright's framenavigated also fires for history/hash updates.
        // CDP reports document commits separately, including same-URL reloads.
        const session = await this.#context.newCDPSession(page);
        tab.documentSession = session;
        tab.documentCommitted = ({ frame }) => {
          // Child-document refs have their own page-script document IDs.
          if (!frame.parentId) {
            this.#revoke(tab); tab.epoch++; tab.console.length = 0;
          }
        };
        session.on('Page.frameNavigated', tab.documentCommitted);
        await session.send('Page.enable');
        const opener = await page.opener();
        tab.openerId = this.#byPage.get(opener);
        if (this.#stopping || excess) {
          throw new TabError(excess ? 'tab_limit' : 'tab_retired');
        }
        await this.#preparePage?.(page, id);
        if (!this.#activeId || tab.openerId && this.#activatePopup?.(page, tab.openerId)) this.switchTo(id);
      } catch (error) {
        // Admission failure cannot orphan a native child outside Stop's debt.
        if (this.#tabs.has(id)) {
          try { await this.close(id); }
          catch (cleanupError) { throw new TabCleanupError([[id, { error, cleanupError }]]); }
        }
        throw error;
      }
    })();
    this.#ready.set(page, ready);
    return ready;
  }
  #track(work) {
    const settled = work.then(() => undefined, error => this.#fault(error));
    this.#tasks.add(settled);
    settled.then(() => this.#tasks.delete(settled));
  }
  #fault(error) {
    if (this.#faults.length === 100) this.#faults.shift();
    this.#faults.push(error);
  }
  #require(id) {
    const tab = this.#tabs.get(id);
    if (!tab) throw new TabError('tab_unknown');
    if (this.#stopping || tab.retiring) throw new TabError('tab_retired');
    return tab;
  }
  #revoke(tab) { if (tab) { tab.refs.clear(); tab.permits.clear(); } }
  #retire(tab) {
    tab.retiring = true;
    this.#revoke(tab);
    if (this.#activeId !== tab.id) return;
    this.#activeId = undefined;
    const opener = this.#tabs.get(tab.openerId);
    const next = opener && !opener.retiring ? opener : [...this.#tabs.values()].find(item => !item.retiring);
    if (next && !this.#stopping) this.switchTo(next.id);
  }
  #forget(tab) {
    this.#retire(tab);
    this.#tabs.delete(tab.id);
    this.#byPage.delete(tab.page);
    // Closing the native page retires its CDP session. Drop our listener too.
    tab.documentSession?.off('Page.frameNavigated', tab.documentCommitted);
    for (const [event, handler] of Object.entries(tab.handlers)) tab.page.off(event, handler);
  }
  #record(tab) {
    return { id: tab.id, runId: this.#runId, sessionId: this.#sessionId,
      openerId: tab.openerId, active: tab.id === this.#activeId, createdOrder: tab.order, url: tab.page.url() };
  }
}

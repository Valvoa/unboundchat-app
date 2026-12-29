import { constants, readlinkSync, statfsSync } from 'node:fs';
import { open, lstat, unlink, mkdir, mkdtemp } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { join, isAbsolute } from 'node:path';

export const DOWNLOAD_POLICY = Object.freeze({
  streams: 2, stages: 32, fileBytes: 50 * 1024 * 1024,
  sessionBytes: 100 * 1024 * 1024, scratchBytes: 128 * 1024 * 1024,
  scratchInodes: 4096, deadlineMs: 30_000,
});
const GUID = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/;
const CHUNK_BYTES = 64 * 1024;
const sameIdentity = (a, b) => a.dev === b.dev && a.ino === b.ino;
const displayName = name => (typeof name === 'string' ? name : 'download')
  .replace(/[\x00-\x1f\x7f/\\]/g, '_').trim().slice(0, 200) || 'download';

export class DownloadStreamError extends Error {
  constructor(reason) {
    super('browser_download_unavailable');
    this.code = 'browser_download_unavailable';
    this.reason = reason;
  }
}

/** A kernel bound includes Playwright's initial artifact directory, native
 * .crdownload files, Chromium's temporary-file fallback and temporary profiles.
 * Never mount in the parent's namespace or apply file rlimits to SQLite.
 */
export async function createDownloadScratch(parentMount) {
  if (!/^mnt:\[\d+\]$/.test(parentMount ?? '') ||
      readlinkSync('/proc/self/ns/mnt') === parentMount) {
    throw new DownloadStreamError('download_mount_namespace_required');
  }
  execFileSync('/usr/bin/mount', ['-t', 'tmpfs', '-o',
    `size=${DOWNLOAD_POLICY.scratchBytes},nr_inodes=${DOWNLOAD_POLICY.scratchInodes},mode=1777,nodev,nosuid,noexec`,
    'unbound-browser-scratch', '/tmp'], { timeout: 5000, stdio: 'ignore' });
  const fs = statfsSync('/tmp', { bigint: true });
  if (fs.type !== 0x01021994n || fs.blocks * fs.bsize > BigInt(DOWNLOAD_POLICY.scratchBytes) ||
      fs.files > BigInt(DOWNLOAD_POLICY.scratchInodes)) {
    throw new DownloadStreamError('download_scratch_limit_unavailable');
  }
  // Chromium's GetTempDir uses TMPDIR; Playwright uses os.tmpdir too. The same
  // mount also covers Chromium's literal /tmp fallback. Neither can grow host
  // profile staging before its GUID becomes visible to JavaScript.
  process.env.TMPDIR = '/tmp';
  process.env.TMP = '/tmp';
  process.env.TEMP = '/tmp';
  const root = await mkdtemp('/tmp/unbound-browser-');
  const directory = join(root, 'downloads');
  await mkdir(directory, { mode: 0o700 });
  return { root, directory };
}

/** Browser.downloadWillBegin is the attribution receipt. No DOM hint, URL map,
 * Network metadata absence, HTTP replacement request or buffered response.
 * Native progress is policy feedback; tmpfs supplies the hard aggregate bound.
 */
export class NativeDownloads {
  static async open({ session, nativeDirectory, directory, locator = directory,
    identity, admitFrame, retire, diagnostic = () => {}, limits = {} }) {
    if (![nativeDirectory, directory, locator].every(isAbsolute)) {
      throw new DownloadStreamError('download_invalid_stage');
    }
    const bounded = {};
    for (const key of ['streams', 'stages', 'fileBytes', 'sessionBytes', 'deadlineMs']) {
      const value = limits[key] ?? DOWNLOAD_POLICY[key];
      if (!Number.isSafeInteger(value) || value < 1 || value > DOWNLOAD_POLICY[key]) {
        throw new DownloadStreamError('download_invalid_limit');
      }
      bounded[key] = value;
    }
    const fd = await open(locator, constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW);
    try {
      const actual = await fd.stat({ bigint: true });
      if (!actual.isDirectory() || (actual.mode & 0o777n) !== 0o700n ||
          (identity && (String(actual.dev) !== identity.dev || String(actual.ino) !== identity.ino))) {
        throw new DownloadStreamError('download_stage_changed');
      }
      return new NativeDownloads({ session, nativeDirectory, directory, fd,
        admitFrame, retire, diagnostic, limits: bounded });
    } catch (error) { await fd.close(); throw error; }
  }

  constructor(options) {
    Object.assign(this, options);
    this.native = new Map();
    this.files = new Map();
    this.tasks = new Set();
    this.completed = [];
    this.bytes = 0;
    this.closed = false;
    this.failed = false;
  }

  fail(reason) {
    if (this.failed) return;
    this.failed = true;
    this.diagnostic(reason);
    // Native retirement is an exact kernel kill, never a timeout result flag.
    // The app joins populated=0 and actual child exit before stage deletion.
    this.retire();
  }

  track(work) {
    this.tasks.add(work);
    work.then(() => this.tasks.delete(work), () => {
      this.tasks.delete(work);
      this.fail('browser_download_cleanup_unsettled');
    });
  }

  begin(event) {
    if (!GUID.test(event.guid ?? '') || this.native.has(event.guid)) {
      this.fail('browser_download_guid_invalid'); return;
    }
    // Even rejected native starts have an owner/deadline until Chromium sends
    // their terminal receipt. A burst cannot create unbounded JS bookkeeping.
    if (this.native.size >= 64) { this.fail('browser_download_native_capacity'); return; }
    const admitted = !this.closed && this.admitFrame(event.frameId) &&
      [...this.native.values()].filter(state => state.admitted).length < this.limits.streams &&
      this.files.size + [...this.native.values()].filter(state => state.admitted).length < this.limits.stages &&
      this.bytes < this.limits.sessionBytes;
    const state = { guid: event.guid, admitted, name: displayName(event.suggestedFilename),
      stopped: !admitted, terminal: false, copy: undefined };
    state.timer = setTimeout(() => this.fail('browser_download_deadline'), this.limits.deadlineMs);
    this.native.set(state.guid, state);
    if (!admitted) this.cancel(state);
  }

  cancel(state) {
    if (state.cancelRequested) return;
    state.stopped = true;
    state.cancelRequested = true;
    this.track(this.session.send('Browser.cancelDownload', { guid: state.guid,
      ...(this.browserContextId ? { browserContextId: this.browserContextId } : {}) }));
  }

  progress(event) {
    const state = this.native.get(event.guid);
    if (!state || state.terminal) { this.fail('browser_download_progress_owner_invalid'); return; }
    if (!Number.isFinite(event.receivedBytes) || event.receivedBytes < 0 ||
        !Number.isFinite(event.totalBytes) || event.totalBytes < 0) {
      this.fail('browser_download_progress_invalid'); return;
    }
    if (event.receivedBytes > this.limits.fileBytes || event.totalBytes > this.limits.fileBytes) {
      this.cancel(state);
    }
    if (event.state === 'inProgress') return;
    if (!['completed', 'canceled'].includes(event.state)) {
      this.fail('browser_download_progress_invalid'); return;
    }
    state.terminal = true;
    if (event.state === 'canceled') {
      // Chromium reports cancellation before its asynchronous DownloadFile
      // teardown necessarily settles. Only kernel retirement proves every
      // writer/FD gone; retain this owner and its timer until that actual exit.
      this.fail('browser_download_native_cancelled');
      return;
    }
    this.track(this.finish(state, event));
  }

  nativePath(state) { return join(this.nativeDirectory, state.guid); }
  filePath(id) { return `/proc/self/fd/${this.fd.fd}/${id}`; }

  async deleteNative(state, expected) {
    for (const path of [this.nativePath(state), `${this.nativePath(state)}.crdownload`]) {
      let actual;
      try { actual = await lstat(path, { bigint: true }); }
      catch (error) { if (error.code === 'ENOENT') continue; throw error; }
      if (!actual.isFile() || (expected && path === this.nativePath(state) && !sameIdentity(actual, expected))) {
        throw new DownloadStreamError('download_native_changed');
      }
      await unlink(path);
    }
  }

  async finish(state, event) {
    let source;
    let sourceIdentity;
    let target;
    let published = false;
    try {
      if (event.state === 'completed' && state.admitted && !state.stopped && !this.closed) {
        const nativePath = this.nativePath(state);
        if (event.filePath !== undefined && event.filePath !== nativePath) {
          throw new DownloadStreamError('download_native_changed');
        }
        source = await open(nativePath, constants.O_RDONLY | constants.O_NOFOLLOW);
        sourceIdentity = await source.stat({ bigint: true });
        if (!sourceIdentity.isFile() || sourceIdentity.size > BigInt(this.limits.fileBytes) ||
            this.bytes + Number(sourceIdentity.size) > this.limits.sessionBytes) {
          state.stopped = true;
        } else {
          target = { id: randomUUID(), bytes: 0, identity: undefined, fd: undefined };
          state.copy = target;
          this.files.set(target.id, target);
          target.fd = await open(this.filePath(target.id), constants.O_WRONLY |
            constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o600);
          target.identity = await target.fd.stat({ bigint: true });
          const chunk = Buffer.alloc(CHUNK_BYTES);
          while (!this.closed && !state.stopped) {
            const { bytesRead } = await source.read(chunk, 0, chunk.length, null);
            if (bytesRead === 0) break;
            if (target.bytes + bytesRead > this.limits.fileBytes ||
                this.bytes + bytesRead > this.limits.sessionBytes) {
              state.stopped = true; break;
            }
            // Reserve before awaiting an exact write; two copies share a budget.
            target.bytes += bytesRead;
            this.bytes += bytesRead;
            let offset = 0;
            while (offset < bytesRead) {
              const { bytesWritten } = await target.fd.write(chunk, offset, bytesRead - offset);
              if (bytesWritten <= 0) throw new DownloadStreamError('download_write_failed');
              offset += bytesWritten;
            }
          }
          const after = await source.stat({ bigint: true });
          if (!sameIdentity(after, sourceIdentity) || after.size !== sourceIdentity.size ||
              target.bytes !== Number(sourceIdentity.size)) state.stopped = true;
          published = !this.closed && !state.stopped;
        }
      }
    } finally {
      // No candidate exists until both exact descriptors and native scratch
      // deletion settle. A failed close/removal triggers kernel retirement.
      let debt;
      if (source) {
        try { await source.close(); } catch (error) { debt = error; }
      }
      if (target?.fd) {
        try { await target.fd.close(); target.fd = undefined; }
        catch (error) { debt ??= error; }
      }
      // Preserve files when an FD close is uncertain. The kernel retirement
      // owner will settle them; an earlier failed close cannot skip its peer.
      if (!debt) {
        try { await this.deleteNative(state, sourceIdentity); }
        catch (error) { debt = error; }
      }
      if (!debt && target && !published) {
        try { await this.remove(target); } catch (error) { debt = error; }
      }
      if (debt) throw debt;
    }
    clearTimeout(state.timer);
    this.native.delete(state.guid);
    if (published) this.completed.push({ path: join(this.directory, target.id),
      name: state.name, bytes: target.bytes });
  }

  async remove(target) {
    if (!target.identity || target.fd) throw new DownloadStreamError('download_cleanup_unsettled');
    const actual = await lstat(this.filePath(target.id), { bigint: true });
    if (!sameIdentity(actual, target.identity) || !actual.isFile()) {
      throw new DownloadStreamError('download_stage_changed');
    }
    await unlink(this.filePath(target.id));
    this.bytes -= target.bytes;
    this.files.delete(target.id);
  }

  take() { return this.completed.splice(0); }

  async acknowledge(path) {
    const id = typeof path === 'string' ? path.split('/').at(-1) : undefined;
    const target = this.files.get(id);
    if (!target || path !== join(this.directory, id) ||
        [...this.native.values()].some(state => state.copy === target)) {
      throw new DownloadStreamError('download_invalid_acknowledgement');
    }
    await this.remove(target);
    return { removed: true };
  }

  async close() {
    this.closed = true;
    for (const state of this.native.values()) if (!state.terminal) this.cancel(state);
    await Promise.allSettled([...this.tasks]);
    if (this.native.size || this.failed) throw new DownloadStreamError('download_cleanup_unsettled');
    for (const target of [...this.files.values()]) await this.remove(target);
    await this.fd.close();
  }
}

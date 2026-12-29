import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { constants, openSync, closeSync, fstatSync, statSync, mkdirSync,
  mkdtempSync, readFileSync, writeSync, readdirSync, lstatSync, unlinkSync,
  rmdirSync, readlinkSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';

const flags = constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW;
const identity = fd => {
  const stat = fstatSync(fd, { bigint: true });
  return { dev: String(stat.dev), ino: String(stat.ino) };
};
const birth = pid => readFileSync(`/proc/${pid}/stat`, 'utf8')
  .split(')').at(-1).trim().split(/\s+/)[19];

// Fixture ownership uses the real kernel boundary, never a driver bypass.
// The existing API remains synchronous at construction, then queued commands
// wait for independently validated bootstrap before being put on the pipe.
export class NativeOwnerFixture {
  constructor() {
    this.token = randomBytes(16).toString('hex');
    const membership = readFileSync('/proc/self/cgroup', 'utf8').trim();
    assert.match(membership, /^0::\/[^\n]*$/);
    let current = membership.slice(3).replace(/\/$/, '');
    let delegated = false;
    for (let depth = 0; depth < 16 && current; depth++) {
      const path = `/sys/fs/cgroup${current}`;
      assert.equal(statSync(path).uid, process.geteuid(), 'user-owned resource delegation required');
      const controls = readFileSync(`${path}/cgroup.subtree_control`, 'utf8').trim().split(/\s+/);
      if (controls.includes('memory') && controls.includes('pids')) { delegated = true; break; }
      current = current.slice(0, current.lastIndexOf('/'));
    }
    assert.ok(delegated, 'memory/pids delegation unavailable');
    this.cgroup = `/sys/fs/cgroup${current}/unbound-browser-fixture-${this.token}`;
    mkdirSync(this.cgroup, { mode: 0o700 });
    this.cgroupFd = openSync(this.cgroup, flags);
    this.cgroupIdentity = identity(this.cgroupFd);
    for (const [name, value] of Object.entries({ 'memory.max': '2147483648',
      'memory.swap.max': '0', 'memory.oom.group': '1', 'pids.max': '512' })) {
      const fd = openSync(`/proc/self/fd/${this.cgroupFd}/${name}`,
        constants.O_WRONLY | constants.O_NOFOLLOW);
      try { assert.equal(writeSync(fd, value), Buffer.byteLength(value)); }
      finally { closeSync(fd); }
      assert.equal(readFileSync(`/proc/self/fd/${this.cgroupFd}/${name}`, 'utf8').trim(), value);
    }
    this.stage = mkdtempSync(join(tmpdir(), 'unbound-browser-fixture-stage-'));
    this.stageFd = openSync(this.stage, flags);
    this.stageIdentity = identity(this.stageFd);
    this.environment = {
      UNBOUND_BROWSER_PARENT_MNT: readlinkSync('/proc/self/ns/mnt'),
      UNBOUND_BROWSER_OWNER: this.token,
      UNBOUND_BROWSER_CGROUP: this.cgroup,
      UNBOUND_BROWSER_CGROUP_DEV: this.cgroupIdentity.dev,
      UNBOUND_BROWSER_CGROUP_INO: this.cgroupIdentity.ino,
    };
    assert.equal(this.populated(), 0);
    this.control('cgroup.kill', '1');
    this.acknowledgment = { ownerAck: this.token, stage: this.stage,
      stageDev: this.stageIdentity.dev, stageIno: this.stageIdentity.ino };
  }

  pinChild(pid) { this.pid = pid; this.birth = birth(pid); }
  guard() {
    for (const [path, fd, expected] of [
      [this.cgroup, this.cgroupFd, this.cgroupIdentity],
      [this.stage, this.stageFd, this.stageIdentity],
    ]) {
      assert.deepEqual(identity(fd), expected);
      const stat = statSync(path, { bigint: true, throwIfNoEntry: true });
      assert.equal(String(stat.dev), expected.dev);
      assert.equal(String(stat.ino), expected.ino);
    }
  }
  control(name, value) {
    this.guard();
    const fd = openSync(`/proc/self/fd/${this.cgroupFd}/${name}`,
      constants.O_WRONLY | constants.O_NOFOLLOW);
    try { assert.equal(writeSync(fd, value), Buffer.byteLength(value)); }
    finally { closeSync(fd); }
  }
  populated() {
    this.guard();
    const event = readFileSync(`/proc/self/fd/${this.cgroupFd}/cgroup.events`, 'utf8');
    const value = /^populated ([01])$/m.exec(event)?.[1];
    assert.notEqual(value, undefined);
    return Number(value);
  }
  admit(receipt) {
    this.guard();
    assert.deepEqual(receipt, { event: 'owner_ready', token: this.token, pid: this.pid,
      cgroupDev: this.cgroupIdentity.dev, cgroupIno: this.cgroupIdentity.ino });
    assert.equal(birth(this.pid), this.birth);
    assert.equal(readFileSync(`/proc/${this.pid}/cgroup`, 'utf8').trim(),
      `0::${this.cgroup.slice('/sys/fs/cgroup'.length)}`);
    assert.ok(readFileSync(`/proc/self/fd/${this.cgroupFd}/cgroup.procs`, 'utf8')
      .split('\n').includes(String(this.pid)));
  }
  admitStage(receipt) {
    this.guard();
    assert.deepEqual(receipt, { event: 'owner_stage_ready', token: this.token,
      pid: this.pid, stageDev: this.stageIdentity.dev, stageIno: this.stageIdentity.ino });
    assert.equal(birth(this.pid), this.birth);
    assert.equal(readFileSync(`/proc/${this.pid}/cgroup`, 'utf8').trim(),
      `0::${this.cgroup.slice('/sys/fs/cgroup'.length)}`);
  }
  async cleanup() {
    if (this.cleaned) return;
    this.control('cgroup.kill', '1');
    const deadline = Date.now() + 5000;
    while (this.populated() !== 0) {
      assert.ok(Date.now() < deadline, 'native owner did not become empty');
      await new Promise(resolve => setTimeout(resolve, 10));
    }
    this.guard();
    rmdirSync(this.cgroup);
    // The caller joins actual child exit before entering this cleanup method.
    const entries = readdirSync(`/proc/self/fd/${this.stageFd}`);
    assert.ok(entries.length <= 32);
    for (const entry of entries) {
      assert.match(entry, /^[a-f0-9-]{36}$/);
      const path = `/proc/self/fd/${this.stageFd}/${entry}`;
      assert.ok(lstatSync(path).isFile());
      unlinkSync(path);
    }
    rmdirSync(this.stage);
    closeSync(this.stageFd);
    closeSync(this.cgroupFd);
    this.cleaned = true;
  }
}

// The synthetic failed-launch peer still proves the real enrollment and ACK.
export function enrollFixturePeer() {
  const env = process.env;
  const cgfd = openSync(env.UNBOUND_BROWSER_CGROUP, flags);
  const cg = identity(cgfd);
  assert.deepEqual(cg, { dev: env.UNBOUND_BROWSER_CGROUP_DEV, ino: env.UNBOUND_BROWSER_CGROUP_INO });
  const fd = openSync(`/proc/self/fd/${cgfd}/cgroup.procs`, constants.O_WRONLY | constants.O_NOFOLLOW);
  try { assert.equal(writeSync(fd, '0'), 1); } finally { closeSync(fd); }
  process.stdout.write(`${JSON.stringify({ event: 'owner_ready', token: env.UNBOUND_BROWSER_OWNER,
    pid: process.pid, cgroupDev: cg.dev, cgroupIno: cg.ino })}\n`);
}

export function admitFixtureStage(ack) {
  assert.equal(ack.ownerAck, process.env.UNBOUND_BROWSER_OWNER);
  const fd = openSync(ack.stage, flags);
  const stage = identity(fd);
  assert.deepEqual(stage, { dev: ack.stageDev, ino: ack.stageIno });
  process.stdout.write(`${JSON.stringify({ event: 'owner_stage_ready',
    token: ack.ownerAck, pid: process.pid,
    stageDev: stage.dev, stageIno: stage.ino })}\n`);
}

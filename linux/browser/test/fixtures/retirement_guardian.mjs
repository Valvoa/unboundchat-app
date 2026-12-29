// Inject a stuck trusted guardian after the real unit has become empty.
import { CodeProcessOwner } from '../../code_process_owner.mjs';
import { createInterface } from 'node:readline';
import { existsSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
const [mode, nonce, lifetime] = process.argv.slice(2);
if (mode === 'finite-child') {
  createInterface({input: process.stdin}).once('line', () => process.exit(0));
} else {
  const emit = value => process.stdout.write(JSON.stringify(value) + '\n');
  const owner = new CodeProcessOwner({nonce, lifetimeMs: Number(lifetime), emit,
    sandbox: fileURLToPath(import.meta.url), sandboxArgs: ['finite-child']});
  if (mode === 'retire') {
    createInterface({input: process.stdin}).once('line', async line => {
      try {
        await owner.adoptReceipt(JSON.parse(line).receipt);
        await owner.close();
      } catch (error) {
        emit({channel: 'owner', event: 'unknown', stage: 'repair', reason: 'unavailable'});
        process.exitCode = 1;
      }
      process.stdin.destroy();
    });
  } else {
    await owner.start();
    let reason;
    const input = createInterface({input: process.stdin});
    input.on('line', line => {
      const message = JSON.parse(line);
      if (message.type !== 'input') return;
      reason = message.data.code === 'reported-deadline' ? 'timedOut' :
        message.data.code === 'unknown' ? 'unavailable' : undefined;
      clearInterval(owner.monitor);
      owner.send(message.data);
      const check = setInterval(() => {
        if (existsSync(owner.receipt.cgroup)) return;
        clearInterval(check); clearInterval(owner.monitor);
        emit({channel: 'sandbox', data: {empty: true}});
      }, 10);
    });
    input.on('close', () => {
      // Model a rejected retirement before systemctl stop, with guardian and
      // --wait wrapper still alive and the original removed inode retained.
      if (reason) emit({channel: 'owner', event: 'unknown', stage: 'retireVerify', reason});
      setInterval(() => {}, 1000);
    });
  }
}

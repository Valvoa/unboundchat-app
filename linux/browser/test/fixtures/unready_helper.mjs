// Stands in for a helper whose engine never comes up: it answers the first
// command the way driver.mjs does after a failed start.
import { createInterface } from 'node:readline';
import { enrollFixturePeer, admitFixtureStage } from '../native_owner_fixture.mjs';
enrollFixturePeer();
let admitted = false;
const lines = createInterface({ input: process.stdin });
lines.on('line', line => {
  const command = JSON.parse(line);
  if (!admitted) {
    if (command.ownerAck !== process.env.UNBOUND_BROWSER_OWNER) process.exit(1);
    admitFixtureStage(command);
    admitted = true;
    return;
  }
  const { id } = command;
  process.stderr.write('browser_engine_launch_timed_out\n');
  process.stdout.write(`${JSON.stringify({ id, error: { code: 'browser_engine_unavailable' } })}\n`);
});
process.stdin.on('end', () => process.exit(0));

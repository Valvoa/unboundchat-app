// Transport-only fixture: native dialog admission is tested with real Chromium.
import { createInterface } from 'node:readline';
import { enrollFixturePeer, admitFixtureStage } from '../native_owner_fixture.mjs';

enrollFixturePeer();
let admitted = false;
createInterface({ input: process.stdin }).on('line', line => {
  const command = JSON.parse(line);
  if (!admitted) {
    admitFixtureStage(command);
    admitted = true;
    return;
  }
  const { id, method } = command;
  const reply = method === 'axSnapshot'
    ? { id, error: { code: 'dialog_pending' } }
    : { id, result: method === 'close' ? { closed: true } : command.params };
  process.stdout.write(`${JSON.stringify(reply)}\n`, () => {
    if (method === 'close') process.exit(0);
  });
});
process.stdin.on('end', () => process.exit(0));

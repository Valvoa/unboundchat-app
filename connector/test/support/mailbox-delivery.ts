// SPDX-License-Identifier: MIT
import { spyOn } from "bun:test";
import { LocalMailbox } from "../../src/e2e/mailbox";

/** Model mailbox delivery loss after admission, without forging stored receipts. */
export function mailboxDeliveryLoss() {
  const subscribe = LocalMailbox.prototype.subscribe;
  let target: { binding: string; recipient: string; sender: string; seq: number } | undefined;
  let dropped = 0;
  const spy = spyOn(LocalMailbox.prototype, "subscribe").mockImplementation(function (this: LocalMailbox, binding, endpoint, receive) {
    return subscribe.call(this, binding, endpoint, envelope => {
      if (target && binding === target.binding && endpoint === target.recipient && envelope.header.sender === target.sender && envelope.header.seq === target.seq) {
        target = undefined;
        dropped++;
        return;
      }
      receive(envelope);
    });
  });
  return {
    withhold(next: NonNullable<typeof target>) { target = next; },
    get dropped() { return dropped; },
    restore() { spy.mockRestore(); },
  };
}

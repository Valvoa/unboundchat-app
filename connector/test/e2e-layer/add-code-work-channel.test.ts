// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { MailboxTrustedAddCodeChannel } from '../../src/e2e/trusted-add-code-channel';

function fixture(supported = true) {
  const frames: any[] = [], logs: string[] = [];
  let wakes = 0, channel: MailboxTrustedAddCodeChannel;
  channel = new MailboxTrustedAddCodeChannel(async outer => {
    frames.push(outer);
    const frame = outer.type === 'add_code_rpc' ? outer.frame as any : outer;
    const response = frame.type === 'add_code_work_subscribe'
      ? supported ? { type: 'add_code_work_ready', request_id: frame.request_id } : { type: 'error', code: 'unknown_operation' }
      : { type: 'add_code_read_requests', requests: [] };
    channel.receive(outer.type === 'add_code_rpc' ? { type: 'add_code_rpc_result', request_id: outer.request_id, response } : response);
  }, code => logs.push(code));
  channel.listen({ ticket: () => { throw Error('unexpected_ticket'); }, status: () => { throw Error('unexpected_status'); }, evidence: () => { throw Error('unexpected_evidence'); },
    read: () => { throw Error('unexpected_read'); }, snapshot: () => ({ statuses: [], plans: [] }) });
  return { channel, frames, logs, wake: () => wakes++, get wakes() { return wakes; } };
}

test('negotiated work wakes replace empty polling and never consume App errors', async () => {
  const f = fixture();
  try {
    expect(await f.channel.subscribeWork(f.wake)).toBe(true);
    await f.channel.synchronize();
    const count = f.frames.length;
    await f.channel.synchronize(true);
    expect(f.frames.length).toBe(count);
    expect(f.channel.receive({ type: 'error', code: 'quota_exceeded' })).toBe(false);
    expect(f.channel.receive({ type: 'add_code_work_available', request_id: f.frames[0].request_id })).toBe(true);
    expect(f.wakes).toBe(1);
    await f.channel.synchronize();
    expect(f.frames.length).toBe(count + 1);
    expect(f.frames.at(-1).type).toBe('add_code_rpc');
    expect(f.logs).toContain('trusted_add_code_work_push_enabled');
  } finally { f.channel.close(); }
});

test('old relay refusal keeps the exact legacy queue exchange', async () => {
  const f = fixture(false);
  try {
    expect(await f.channel.subscribeWork(f.wake)).toBe(false);
    await f.channel.synchronize();
    expect(f.frames.at(-1)).toEqual({ type: 'add_code_read_poll', limit: 8 });
    expect(f.logs).toContain('trusted_add_code_work_push_unsupported');
  } finally { f.channel.close(); }
});

test('metadata admission leaves queued catch-up work dirty until the normal drain', async () => {
  const frames: string[] = [], logs: string[] = [];
  let channel: MailboxTrustedAddCodeChannel;
  channel = new MailboxTrustedAddCodeChannel(async outer => {
    const frame = outer.type === 'add_code_rpc' ? outer.frame as any : outer;
    frames.push(String(frame.type));
    const response = frame.type === 'add_code_work_subscribe'
      ? { type: 'add_code_work_ready', request_id: frame.request_id }
      : frame.type === 'add_code_status_register'
        ? { type: 'add_code_status_registered', pair_id: frame.route.pair_id }
        : { type: 'add_code_read_requests', requests: [] };
    channel.receive(outer.type === 'add_code_rpc'
      ? { type: 'add_code_rpc_result', request_id: outer.request_id, response } : response);
  }, code => logs.push(code));
  channel.listen({ ticket: () => { throw Error('unexpected_ticket'); },
    status: () => { throw Error('unexpected_status'); }, evidence: () => { throw Error('unexpected_evidence'); },
    read: () => { throw Error('unexpected_read'); },
    snapshot: () => ({ statuses: [{ pair_id: 'ab'.repeat(16) }], plans: [] }) });
  try {
    await channel.subscribeWork(() => {});
    await channel.synchronizeMetadata();
    await channel.synchronizeMetadata();
    expect(frames).toEqual(['add_code_work_subscribe', 'add_code_status_register']);
    await channel.synchronize();
    expect(frames.at(-1)).toBe('add_code_read_poll');
    await channel.synchronize();
    expect(frames).toHaveLength(3);
    expect(logs).toContain('trusted_add_code_phase_metadata_ms');
  } finally { channel.close(); }
});

test.each([[3, false], [3, true], [8, false], [8, true]] as const)('queued read page yields without repolling, size=%s wake=%s', async (size, wake) => {
  let channel: MailboxTrustedAddCodeChannel, polls = 0;
  let subscription: string;
  const completed: string[] = [], logs: string[] = [];
  channel = new MailboxTrustedAddCodeChannel(async outer => {
    const frame = outer.type === 'add_code_rpc' ? outer.frame as any : outer;
    let response: any;
    if (frame.type === 'add_code_work_subscribe') {
      subscription = frame.request_id;
      response = { type: 'add_code_work_ready', request_id: frame.request_id };
    } else if (frame.type === 'add_code_read_poll') {
      response = { type: 'add_code_read_requests', requests: polls++ === 0
        ? Array.from({ length: size }, (_, n) => ({ kind: 'join_status', endpoint: 'endpoint', request: { request_id: String(n) } })) : [] };
    } else {
      expect(frame.type).toBe('add_code_read_result');
      if (wake && !completed.length) channel.receive({ type: 'add_code_work_available', request_id: subscription });
      completed.push(frame.request_id);
      response = { type: 'add_code_read_result_stored', request_id: frame.request_id };
    }
    channel.receive(outer.type === 'add_code_rpc'
      ? { type: 'add_code_rpc_result', request_id: outer.request_id, response } : response);
  }, code => logs.push(code));
  channel.listen({ ticket: () => { throw Error('unexpected_ticket'); },
    status: () => { throw Error('unexpected_status'); }, evidence: () => { throw Error('unexpected_evidence'); },
    read: (_kind, _endpoint, request) => ({ request_id: request.request_id }) as any,
    snapshot: () => ({ statuses: [], plans: [] }) });
  try {
    await channel.subscribeWork(() => {});
    await channel.synchronize();
    expect(completed).toEqual(['0', '1']);
    expect(polls).toBe(1);
    expect(logs).toContain('trusted_add_code_read_yielded');
    for (let n = 2; n < size; n += 2) {
      await channel.synchronize();
      expect(polls).toBe(1);
    }
    expect(completed).toEqual(Array.from({ length: size }, (_, n) => String(n)));
    await channel.synchronize();
    expect(polls).toBe(size === 8 || wake ? 2 : 1);
  } finally { channel.close(); }
});

test('a wake during queue drain is retained for a follow-up read', async () => {
  const f = fixture();
  try {
    await f.channel.subscribeWork(f.wake);
    await f.channel.synchronize();
    const request_id = f.frames[0].request_id;
    f.channel.receive({ type: 'add_code_work_available', request_id });
    const count = f.frames.length;
    await f.channel.synchronize();
    expect(f.frames.length).toBe(count + 1);
    f.channel.receive({ type: 'add_code_work_available', request_id });
    await f.channel.synchronize();
    expect(f.frames.length).toBe(count + 2);
  } finally { f.channel.close(); }
});

test('offer registration and delivery use one correlated exchange with the original seal', async () => {
  const frames: any[] = [], request_id = 'ab'.repeat(16);
  let channel: MailboxTrustedAddCodeChannel;
  channel = new MailboxTrustedAddCodeChannel(async frame => {
    frames.push(frame);
    channel.receive(frame.type === 'add_code_work_subscribe'
      ? { type: 'add_code_work_ready', request_id: frame.request_id }
      : { type: 'add_code_rpc_result', request_id: frame.request_id, response: { type: 'add_code_offer_published', ticket_id: request_id, pair_id: request_id, id: request_id } });
  }, () => {});
  try {
    await channel.subscribeWork(() => {});
    const route = { ticket_id: request_id, pair_id: request_id, expires: Date.now() + 600000, header: {} };
    const envelope = { header: { id: request_id }, ciphertext: 'PRIVATE_SEAL_CANARY' } as any;
    await channel.registerOffer(route, envelope);
    expect(frames).toHaveLength(2);
    expect(frames[1].frame).toEqual({ type: 'add_code_offer_publish', ticket_id: request_id, header: {}, pair_id: request_id, envelope });
  } finally { channel.close(); }
});

test('correlated quota diagnostics record the fixed scope and elapsed phase without packet data', async () => {
  const logs: { code: string; count: number | undefined }[] = [];
  let channel: MailboxTrustedAddCodeChannel;
  channel = new MailboxTrustedAddCodeChannel(async frame => {
    channel.receive(frame.type === 'add_code_work_subscribe'
      ? { type: 'add_code_work_ready', request_id: frame.request_id }
      : { type: 'add_code_rpc_result', request_id: frame.request_id, quota_scope: 'member_binding', response: { type: 'error', code: 'quota_exceeded' } });
  }, (code, count) => logs.push({ code, count }));
  channel.listen({ ticket: () => { throw Error('unexpected_ticket'); }, status: () => { throw Error('unexpected_status'); }, evidence: () => { throw Error('unexpected_evidence'); }, read: () => { throw Error('unexpected_read'); }, snapshot: () => ({ statuses: [], plans: [] }) });
  try {
    await channel.subscribeWork(() => {});
    await expect(channel.synchronize()).rejects.toThrow('quota_exceeded');
    expect(logs.filter(row => row.code === 'trusted_add_code_quota_member_binding')).toHaveLength(1);
    expect(logs.some(row => row.code === 'trusted_add_code_phase_read_ms' && Number.isSafeInteger(row.count))).toBe(true);
    expect(logs.some(row => row.code === 'trusted_add_code_queue_ms' && Number.isSafeInteger(row.count))).toBe(true);
    expect(logs.every(row => /^[a-z_]{1,64}$/.test(row.code))).toBe(true);
  } finally { channel.close(); }
});

test('a malformed correlated reply fences the channel instead of reaching the App reader', async () => {
  const logs: string[] = [], aborted: string[] = [];
  let channel: MailboxTrustedAddCodeChannel;
  channel = new MailboxTrustedAddCodeChannel(async frame => {
    if (frame.type === 'add_code_work_subscribe') {
      channel.receive({ type: 'add_code_work_ready', request_id: frame.request_id });
    } else {
      expect(channel.receive({ type: 'add_code_rpc_result', request_id: frame.request_id,
        response: { type: 'unexpected_reply' } })).toBe(true);
    }
  }, code => logs.push(code), error => aborted.push(error.message));
  channel.listen({ ticket: () => { throw Error('unexpected_ticket'); }, status: () => { throw Error('unexpected_status'); }, evidence: () => { throw Error('unexpected_evidence'); },
    read: () => { throw Error('unexpected_read'); }, snapshot: () => ({ statuses: [], plans: [] }) });
  try {
    await channel.subscribeWork(() => {});
    await expect(channel.synchronize()).rejects.toThrow('mailbox_receipt_mismatch');
    expect(logs).toContain('trusted_add_code_channel_delivery_unknown');
    expect(logs).toContain('trusted_add_code_channel_fenced');
    expect(aborted).toEqual(['mailbox_receipt_mismatch']);
  } finally { channel.close(); }
});

test('App errors stay with the App reader while a correlated drain is pending', async () => {
  let channel: MailboxTrustedAddCodeChannel, finish: (() => void) | undefined;
  let wakeDuringRead = false, reads = 0;
  channel = new MailboxTrustedAddCodeChannel(async frame => {
    if (frame.type === 'add_code_work_subscribe') {
      channel.receive({ type: 'add_code_work_ready', request_id: frame.request_id });
      finish = () => { channel.receive({ type: 'add_code_work_available', request_id: frame.request_id }); };
    } else {
      reads++;
      expect(channel.receive({ type: 'error', code: 'quota_exceeded' })).toBe(false);
      if (!wakeDuringRead) { wakeDuringRead = true; finish!(); }
      channel.receive({ type: 'add_code_rpc_result', request_id: frame.request_id,
        response: { type: 'add_code_read_requests', requests: [] } });
    }
  }, () => {});
  channel.listen({ ticket: () => { throw Error('unexpected_ticket'); }, status: () => { throw Error('unexpected_status'); }, evidence: () => { throw Error('unexpected_evidence'); },
    read: () => { throw Error('unexpected_read'); }, snapshot: () => ({ statuses: [], plans: [] }) });
  try {
    await channel.subscribeWork(() => {});
    await channel.synchronize();
    await channel.synchronize();
    expect(reads).toBe(2);
    await channel.synchronize();
    expect(reads).toBe(2);
  } finally { channel.close(); }
});

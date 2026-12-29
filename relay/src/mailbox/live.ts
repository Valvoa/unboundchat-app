// SPDX-License-Identifier: MIT
/** A valid delivery can race the recipient leaving without faulting the sender. */
export class LivePeerOfflineError extends Error {
  constructor() { super('live_offline'); this.name = 'LivePeerOfflineError'; }
}

/** Volatile pull lane. Only sealed bytes enter this object; nothing is persisted.
 * A separate authenticated socket must negotiate it before any live I/O.
 * Pulling one packet per request bounds the socket writer, including slow peers.
 */
export class VolatileLiveLane {
  private readonly peers = new Map<string, { endpoint: string; binding: string; packets: string[]; bytes: number }>();
  open(connection: string, binding: string, endpoint: string): void {
    if (this.peers.has(connection) || this.peers.size >= 64) throw Error('live_limit');
    if ([...this.peers.values()].some(p => p.binding === binding && p.endpoint === endpoint)) throw Error('live_busy');
    this.peers.set(connection, { binding, endpoint, packets: [], bytes: 0 });
  }
  has(connection: string): boolean { return this.peers.has(connection); }
  send(connection: string, recipient: string, packet: string): void {
    const sender = this.peers.get(connection);
    if (!sender) throw Error('live_closed');
    if (typeof packet !== 'string' || packet.length > 300000) throw Error('live_limit');
    // The route has no keys. Validate the sealed shape, never accept raw RFB.
    const sealed = JSON.parse(packet);
    if (Object.keys(sealed).sort().join(',') !== 'ciphertext,enc,header,signature' ||
        !/^[0-9a-f]{64}$/.test(sealed.enc) || !/^[0-9a-f]{128}$/.test(sealed.signature) ||
        typeof sealed.ciphertext !== 'string' || sealed.ciphertext.length < 32 || sealed.ciphertext.length % 2 !== 0 || !/^[0-9a-f]+$/.test(sealed.ciphertext)) throw Error('live_shape');
    const h = sealed.header;
    if (!h || Object.keys(h).sort().join(',') !== 'binding,epoch,extension,list_hash,recipient,sender,v' ||
        h.v !== 1 || h.extension !== 'desktop_stream_v1' || h.binding !== sender.binding ||
        h.sender !== sender.endpoint || h.recipient !== recipient ||
        !Number.isSafeInteger(h.epoch) || h.epoch < 1 || !/^[0-9a-f]{64}$/.test(h.list_hash)) throw Error('live_scope');
    const peer = [...this.peers.values()].find(p => p.binding === sender.binding && p.endpoint === recipient);
    if (!peer) throw new LivePeerOfflineError();
    if (peer.packets.length >= 8 || peer.bytes + packet.length > 524288) {
      // No lossy splice, retries, or spill to disk. The caller must reconnect.
      this.close(connection);
      throw Error('live_overflow');
    }
    peer.packets.push(packet); peer.bytes += packet.length;
  }
  pull(connection: string): string | null {
    const peer = this.peers.get(connection);
    if (!peer) throw Error('live_closed');
    const packet = peer.packets.shift() ?? null;
    if (packet) peer.bytes -= packet.length;
    return packet;
  }
  close(connection: string): void {
    const peer = this.peers.get(connection);
    if (peer) { peer.packets.fill(''); peer.packets.length = 0; peer.bytes = 0; }
    this.peers.delete(connection);
  }
}

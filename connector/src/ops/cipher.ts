// SPDX-License-Identifier: MIT
import { createCipheriv, createDecipheriv, randomBytes } from "node:crypto";
import { line, lines, requireOps, type ByteStream } from "./common";

export interface BackupCipher {
  readonly format: string;
  encrypt(plaintext: ByteStream): ByteStream;
  decrypt(ciphertext: ByteStream): ByteStream;
}
/** TEST ONLY: symmetric key injection, NOT the Phase 2 owner-key envelope format.
 * Real authenticated encryption keeps local fixtures from writing plaintext backups.
 * Each archive has a fresh nonce prefix; sequence and final marker are authenticated.
 */
export class TestBackupCipher implements BackupCipher {
  readonly format = "TEST-ONLY-aes256gcm-v1";
  private readonly key: Buffer;
  constructor(key: Uint8Array) { requireOps(key.length === 32, "backup_key_invalid"); this.key = Buffer.from(key); }
  async *encrypt(input: ByteStream): ByteStream {
    const prefix = randomBytes(8); let sequence = 0;
    yield line({ testCipher: this.format, nonce: prefix.toString("base64url") });
    const seal = (bytes: Uint8Array, end: boolean) => {
      requireOps(sequence < 0xffffffff, "archive_limit");
      const nonce = Buffer.alloc(12); prefix.copy(nonce); nonce.writeUInt32BE(sequence, 8);
      const cipher = createCipheriv("aes-256-gcm", this.key, nonce);
      cipher.setAAD(Buffer.from(`${this.format}:${sequence}:${end}`));
      const ciphertext = Buffer.concat([cipher.update(bytes), cipher.final()]);
      return line({ sequence: sequence++, end, bytes: ciphertext.toString("base64"), tag: cipher.getAuthTag().toString("base64") });
    };
    for await (const bytes of input) {
      for (let start = 0; start < bytes.length; start += 65536) yield seal(bytes.subarray(start, start + 65536), false);
    }
    yield seal(new Uint8Array(), true);
  }
  async *decrypt(input: ByteStream): ByteStream {
    let prefix: Buffer | undefined, sequence = 0, ended = false;
    for await (const raw of lines(input)) {
      const frame = JSON.parse(raw);
      if (!prefix) {
        requireOps(frame.testCipher === this.format && /^[A-Za-z0-9_-]{11}$/.test(frame.nonce), "backup_cipher_invalid");
        prefix = Buffer.from(frame.nonce, "base64url"); continue;
      }
      requireOps(!ended && frame.sequence === sequence && sequence < 0xffffffff && typeof frame.end === "boolean" &&
        typeof frame.bytes === "string" && frame.bytes.length <= 87384 && typeof frame.tag === "string", "backup_cipher_invalid");
      const nonce = Buffer.alloc(12); prefix.copy(nonce); nonce.writeUInt32BE(sequence++, 8);
      const decipher = createDecipheriv("aes-256-gcm", this.key, nonce);
      decipher.setAAD(Buffer.from(`${this.format}:${frame.sequence}:${frame.end}`));
      const tag = Buffer.from(frame.tag, "base64"); requireOps(tag.length === 16, "backup_cipher_invalid");
      decipher.setAuthTag(tag);
      const plain = Buffer.concat([decipher.update(Buffer.from(frame.bytes, "base64")), decipher.final()]);
      if (frame.end) { requireOps(plain.length === 0, "backup_cipher_invalid"); ended = true; }
      else { requireOps(plain.length > 0 && plain.length <= 65536, "backup_cipher_invalid"); yield plain; }
    }
    requireOps(ended, "archive_truncated");
  }
}

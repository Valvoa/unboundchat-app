// SPDX-License-Identifier: MIT
import { connectStockFixtureHermes, fixtureClientIp } from "./stock-fixture";
/**
 * PR-R: the stock upload route accepts a percent-encoded `x-media-filename`
 * and a `Content-Type` that carries parameters.
 *
 * Stock (`gateway/relay/media.py`) sends the file name raw today, so a
 * non-ASCII name never leaves the Hermes host — Python's http client cannot
 * latin-1 encode it. These tests pin the relay behaviour the upstream fix
 * needs, and pin that a raw ASCII name — literal `%` included — is untouched.
 */
import { runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { createDescriptorFrame } from "../src/protocol";
import {
  parseStockMediaHeaders,
  validateMediaMime,
} from "../src/private-media";
import {
  enrollGateway,
  hermesAuthToken,
  qualifyMediaGateway,
} from "./helpers";

const CYRILLIC = "Тест документа.txt";
/** What `urllib.parse.quote(name, safe="")` produces for CYRILLIC. */
const CYRILLIC_PCT =
  "%D0%A2%D0%B5%D1%81%D1%82%20%D0%B4%D0%BE%D0%BA%D1%83%D0%BC%D0%B5%D0%BD%D1%82%D0%B0.txt";

function stockHeaders(filename: string, mime = "application/pdf"): Headers {
  return new Headers({
    "content-type": mime,
    "content-length": "11",
    "x-media-filename": filename,
  });
}

function stockFilename(value: string): string {
  return parseStockMediaHeaders(stockHeaders(value)).filename;
}

describe("stock media filename decoding", () => {
  it("decodes a percent-encoded UTF-8 name", () => {
    expect(stockFilename(CYRILLIC_PCT)).toBe(CYRILLIC);
  });

  it("decodes the RFC 5987 form, in either case", () => {
    expect(stockFilename(`UTF-8''${CYRILLIC_PCT}`)).toBe(CYRILLIC);
    expect(stockFilename(`utf-8''${CYRILLIC_PCT}`)).toBe(CYRILLIC);
  });

  it("leaves a name without a percent sign exactly as sent", () => {
    // A comma is an ordinary name character, so it is kept too.
    for (
      const name of [
        "report.pdf",
        "a b&c;d=e.txt",
        "+2B.bin",
        "'x'.bin",
        "Report 1,2.01.pdf",
      ]
    ) {
      expect(stockFilename(name)).toBe(name);
    }
  });

  it("keeps a literal percent that is not a valid escape", () => {
    // Stock sends raw names today, so these already reach us and must not
    // change meaning when the decoder is added.
    expect(stockFilename("100%.txt")).toBe("100%.txt");
    expect(stockFilename("a%zz.txt")).toBe("a%zz.txt");
    expect(stockFilename("%")).toBe("%");
    expect(stockFilename("50%-%off.txt")).toBe("50%-%off.txt");
    // Well-formed escapes that decode to invalid UTF-8 are not an encoding
    // either: %E9 alone is latin-1 "é", never a UTF-8 sequence.
    expect(stockFilename("caf%E9.txt")).toBe("caf%E9.txt");
    // Overlong UTF-8 for "/" is rejected by the strict decoder, so the value
    // stays literal rather than becoming a separator.
    expect(stockFilename("a%C0%AFb.txt")).toBe("a%C0%AFb.txt");
  });

  it("refuses a malformed escape when RFC 5987 declares the encoding", () => {
    for (const value of ["UTF-8''100%.txt", "UTF-8''caf%E9.txt", "UTF-8''"]) {
      expect(() => stockFilename(value))
        .toThrowError("invalid_media_filename");
    }
  });

  it("applies today's name rules to the decoded value", () => {
    for (
      const value of [
        "%2E%2E%2Fx", // ../x
        "..%2Fx",
        "%2E%2E", // ..
        "%2E", // .
        "a%00b", // NUL
        "a%0D%0Ab", // CR LF
        "a%7Fb", // DEL
        "a%5Cb", // backslash
        `${"%D1%8F".repeat(256)}.txt`, // 257 scalars
      ]
    ) {
      expect(() => stockFilename(value))
        .toThrowError("invalid_media_filename");
    }
  });

  it("rejects an over-long decoded name by bytes as well as scalars", () => {
    // 250 four-byte scalars plus 40 ASCII is 1_040 bytes, under 255 scalars.
    const value = `${"%F0%9F%A7%BF".repeat(250)}${"a".repeat(40)}`;
    expect(() => stockFilename(value)).toThrowError("invalid_media_filename");
  });

  it("still refuses the app's canonical header on the stock route", () => {
    const headers = stockHeaders(CYRILLIC_PCT);
    headers.set("x-media-filename-utf8", "cGhvdG8ucG5n");
    expect(() => parseStockMediaHeaders(headers))
      .toThrowError("invalid_media_filename");
  });
});

describe("media MIME parameters", () => {
  it("stores the bare type when parameters are present", () => {
    expect(validateMediaMime("text/plain; charset=utf-8")).toBe("text/plain");
    expect(validateMediaMime("TEXT/PLAIN;charset=UTF-8")).toBe("text/plain");
    expect(validateMediaMime("application/pdf ; name=a.pdf"))
      .toBe("application/pdf");
    expect(validateMediaMime("image/png")).toBe("image/png");
  });

  it("keeps every rejection the bare type had", () => {
    for (
      const value of [
        "multipart/form-data; boundary=x",
        "message/rfc822; charset=utf-8",
        "; charset=utf-8",
        "  ; charset=utf-8",
        ";",
        "",
        "text; charset=utf-8",
        "text/; charset=utf-8",
        "a/b c; charset=utf-8",
        `text/${"p".repeat(128)}; charset=utf-8`,
      ]
    ) {
      expect(() => validateMediaMime(value))
        .toThrowError("unsupported_media_type");
    }
  });
});

describe("stock upload route with an encoded name", () => {
  it("projects the decoded name and the bare MIME to the app", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Encoded names",
    });
    const deviceId = crypto.randomUUID();
    const device = await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId,
    });
    const profile = await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["private_media"],
    });
  const hermes = await connectStockFixtureHermes(gateway);
    try {
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      expect(await hermes.next()).toEqual(createDescriptorFrame("linked", true));
      const warm = await gateway.stub.submitUserMessage({
        ...gateway.access,
        channelId: channel.channelId,
        clientMessageId: crypto.randomUUID(),
        text: "owner probe",
      });
      const inbound = await hermes.next() as {
        event: { source: { user_id: string } };
        bufferId: string;
      };
      hermes.send({ type: "inbound_ack", bufferId: inbound.bufferId });
      const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
      const bytes = new TextEncoder().encode("stock bytes");
      const upload = await SELF.fetch("https://relay.test/relay/media", {
        method: "POST",
        headers: {
          authorization: `Bearer ${token}`,
          "cf-connecting-ip": fixtureClientIp(gateway.accountId),
          "content-type": "text/plain; charset=utf-8",
          "content-length": String(bytes.byteLength),
          "x-media-filename": CYRILLIC_PCT,
        },
        body: bytes,
      });
      expect(upload.status).toBe(201);
      const stored = await upload.json() as { id: string };
      // Stock names the file raw in the send_media action, and the relay only
      // accepts one that matches the stored intent: without decoding, these
      // two spellings disagree and the send is refused.
      hermes.send({
        type: "outbound",
        requestId: crypto.randomUUID().replaceAll("-", ""),
        action: {
          op: "send_media",
          chat_id: channel.channelId,
          content: "encoded caption",
          media_kind: "document",
          source_url: `https://relay.test/relay/media/${stored.id}`,
          filename: CYRILLIC,
          metadata: { user_id: inbound.event.source.user_id },
        },
      });
      expect(await hermes.next()).toMatchObject({ result: { success: true } });
      const page = await gateway.stub.readEventsV2({
        ...gateway.access,
        deviceId,
        deviceGeneration: device.deviceGeneration,
        capabilityRevision: profile.capabilityRevision,
        acceptedCapabilities: [...fixedBaseV2Capabilities, "private_media"],
        afterCursor: warm.sequence,
        limit: 10,
      });
      expect(page.kind).toBe("events");
      expect(page.events[0]).toMatchObject({
        metadata: {
          contentKind: "media",
          media: {
            mediaId: stored.id,
            mime: "text/plain",
            filename: CYRILLIC,
            kind: "document",
          },
        },
      });
    } finally {
      hermes.close();
    }
  });

  it("rejects a decoded traversal name with today's invalid-name status", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
    // The header parse runs before the body is touched, so an empty body keeps
    // workerd from complaining about a request stream nobody read.
    const response = await SELF.fetch("https://relay.test/relay/media", {
      method: "POST",
      headers: {
        authorization: `Bearer ${token}`,
        "content-type": "application/pdf",
        "content-length": "11",
        "x-media-filename": "%2E%2E%2Fescape.pdf",
      },
    });
    expect(response.status).toBe(422);
    expect(await response.json()).toEqual({ error: "invalid_media_filename" });
    // Nothing was stored for the refused request.
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM media_objects",
        ).one().count,
      ).toBe(0);
    });
  });
});

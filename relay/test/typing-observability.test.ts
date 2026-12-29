// SPDX-License-Identifier: MIT
import { runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { AUTHENTICATED_HERMES_COSMETIC_FRAME_RATE_LIMIT } from "../src/limits";
import { observeSqlCursor } from "../src/sql-budget";
import {
  TYPING_SUMMARY_WINDOW_MS,
  TypingObservability,
  typingRefusalForError,
} from "../src/typing-observability";
import {
  connectHermes,
  enrollGateway,
  type EnrolledGateway,
  SocketDriver,
} from "./helpers";

interface Summary {
  kind: string;
  trigger: string;
  windowMs: number;
  frames: number;
  sent: number;
  recipients: number;
  noRecipients: number;
  filtered: number;
  refused: Record<string, number>;
}

function recorder(start = 1_000_000) {
  const clock = { now: start };
  const lines: string[] = [];
  const observer = new TypingObservability(
    () => clock.now,
    (line) => lines.push(line),
  );
  const summaries = () => lines.map((line) => JSON.parse(line) as Summary);
  return { clock, lines, observer, summaries };
}

describe("typing observability summary", () => {
  it("logs the first outcome, then one windowed summary, never per frame", () => {
    const { clock, observer, summaries } = recorder();
    observer.delivered({ recipients: 0, filtered: 1 });
    expect(summaries()).toEqual([{
      kind: "typing_summary",
      trigger: "frame",
      windowMs: 0,
      frames: 1,
      sent: 1,
      recipients: 0,
      noRecipients: 1,
      filtered: 1,
      refused: {},
    }]);

    for (let i = 0; i < 50; i++) {
      clock.now += 100;
      observer.delivered({ recipients: 2, filtered: 0 });
    }
    observer.refuse("budget");
    observer.refuse("budget");
    observer.refuse("unknown_channel");
    observer.refuse("stale_connection");
    expect(summaries()).toHaveLength(1);

    clock.now = 1_000_000 + TYPING_SUMMARY_WINDOW_MS;
    observer.refuse("not_ready");
    expect(summaries()).toHaveLength(2);
    expect(summaries()[1]).toEqual({
      kind: "typing_summary",
      trigger: "frame",
      windowMs: TYPING_SUMMARY_WINDOW_MS - 100,
      frames: 55,
      sent: 50,
      recipients: 100,
      noRecipients: 0,
      filtered: 0,
      refused: {
        budget: 2,
        not_ready: 1,
        stale_connection: 1,
        unknown_channel: 1,
      },
    });
    expect(observer.recorded).toBe(56);
  });

  it("flushes pending counts at alarm/close and stays quiet when idle", () => {
    const { observer, summaries } = recorder();
    observer.flush("close");
    expect(summaries()).toEqual([]);
    observer.refuse("error");
    observer.refuse("malformed");
    observer.delivered({ recipients: 1, filtered: 0 });
    observer.flush("alarm");
    observer.flush("close");
    expect(summaries().map((line) => [line.trigger, line.frames, line.refused]))
      .toEqual([
        ["frame", 1, { error: 1 }],
        ["alarm", 2, { malformed: 1 }],
      ]);
  });

  it("never lets a broken log sink change the typing outcome", () => {
    const observer = new TypingObservability(() => 0, () => {
      throw new Error("sink_down");
    });
    expect(() => observer.refuse("budget")).not.toThrow();
    expect(() => observer.flush("close")).not.toThrow();
  });

  it("maps only fixed error tokens to refusal reasons", () => {
    expect(typingRefusalForError(new Error("account_access_denied")))
      .toBe("account_inactive");
    expect(typingRefusalForError(new Error("stale_connection")))
      .toBe("stale_connection");
    expect(typingRefusalForError(new Error("channel_not_found")))
      .toBe("unknown_channel");
    expect(typingRefusalForError(new Error("PRIVATE wire text")))
      .toBe("error");
    expect(typingRefusalForError("channel_not_found")).toBe("error");
  });
});

describe("gateway typing observability", () => {
  it("summarizes sent recipients and refusal reasons without extra SQL", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Typing observability",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const app = await openBase(gateway, deviceId);
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    const { clock, lines, observer, summaries } = recorder();
    const typing = (requestId: string, action: Record<string, unknown> = {}) =>
      JSON.stringify({
        type: "outbound",
        requestId,
        action: { op: "typing", chat_id: channel.channelId, ...action },
      });

    await runInDurableObject(gateway.stub, async (instance, state) => {
      Reflect.set(instance, "typingObservability", observer);
      const socket = state.getWebSockets("hermes")[0]!;
      // Before hello the frame is dropped; that is the first logged outcome.
      await instance.webSocketMessage(socket, typing("before-hello"));
    });
    expect(summaries()).toMatchObject([{
      trigger: "frame",
      frames: 1,
      sent: 0,
      refused: { not_ready: 1 },
    }]);

    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    const sentRows = await runInDurableObject(
      gateway.stub,
      async (instance, state) => {
        const socket = state.getWebSockets("hermes")[0]!;
        const measured = await measure(state.storage.sql, async () => {
          for (let i = 0; i < 5; i++) {
            await instance.webSocketMessage(socket, typing(`sent-${i}`));
          }
        });
        await instance.webSocketMessage(
          socket,
          typing("unknown", { chat_id: "missing-channel-PRIVATE" }),
        );
        await instance.webSocketMessage(
          socket,
          typing("bad-metadata", { metadata: "PRIVATE" }),
        );
        await instance.webSocketMessage(
          socket,
          typing("bad-content", { content: 7 }),
        );
        state.storage.sql.exec(
          `UPDATE rate_windows SET request_count = ?
           WHERE scope = 'authenticated_hermes_cosmetic_frames'`,
          AUTHENTICATED_HERMES_COSMETIC_FRAME_RATE_LIMIT,
        );
        await instance.webSocketMessage(socket, typing("over-budget"));
        return measured;
      },
    );
    // Nine more outcomes inside the window: still only the first line.
    expect(summaries()).toHaveLength(1);
    // Pinned to the pre-observability cost of these five frames with one live
    // app socket (87 rows each): the counters must not add any SQL.
    expect(sentRows).toBeLessThanOrEqual(435);

    clock.now += TYPING_SUMMARY_WINDOW_MS;
    await runInDurableObject(gateway.stub, async (instance, state) => {
      state.storage.sql.exec(
        `UPDATE rate_windows SET request_count = 0
         WHERE scope = 'authenticated_hermes_cosmetic_frames'`,
      );
      const socket = state.getWebSockets("hermes")[0]!;
      await instance.webSocketMessage(socket, typing("window-end"));
    });
    expect(summaries()).toHaveLength(2);
    expect(summaries()[1]).toEqual({
      kind: "typing_summary",
      trigger: "frame",
      windowMs: TYPING_SUMMARY_WINDOW_MS,
      frames: 10,
      sent: 6,
      recipients: 6,
      noRecipients: 0,
      filtered: 0,
      refused: {
        budget: 1,
        malformed: 1,
        invalid_content: 1,
        unknown_channel: 1,
      },
    });
    expect(lines.join("\n")).not.toContain("PRIVATE");
    expect(lines.join("\n")).not.toContain(channel.channelId);

    // A pending outcome is flushed by the existing socket-close callback.
    await runInDurableObject(gateway.stub, async (instance, state) => {
      const socket = state.getWebSockets("hermes")[0]!;
      await instance.webSocketMessage(socket, typing("before-close"));
      const appSocket = state.getWebSockets("app")[0]!;
      await instance.webSocketClose(appSocket, 1000, "test_done", true);
    });
    expect(summaries()).toHaveLength(3);
    expect(summaries()[2]).toMatchObject({
      trigger: "close",
      frames: 1,
      sent: 1,
      recipients: 1,
    });
    app.close();
    hermes.close();
  });
});

async function measure(
  sql: SqlStorage,
  work: () => Promise<void>,
): Promise<number> {
  const exec = sql.exec;
  let rows = 0;
  sql.exec = function <T extends Record<string, SqlStorageValue>>(
    query: string,
    ...values: SqlStorageValue[]
  ) {
    const cursor = exec.call(sql, query, ...values) as SqlStorageCursor<T>;
    return observeSqlCursor(cursor, (delta) => {
      rows += delta;
    }, () => {
      throw new Error("measurement incomplete");
    });
  };
  try {
    await work();
    return rows;
  } finally {
    sql.exec = exec;
  }
}

async function openBase(
  gateway: EnrolledGateway,
  deviceId: string,
): Promise<SocketDriver> {
  const response = await SELF.fetch(
    `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/live` +
      `?deviceId=${deviceId}`,
    {
      headers: {
        upgrade: "websocket",
        authorization: `Bearer test-account:${gateway.accountId}`,
      },
    },
  );
  if (response.status !== 101 || response.webSocket === null) {
    throw new Error(`test_live_upgrade_failed_${response.status}`);
  }
  response.webSocket.accept();
  return new SocketDriver(response.webSocket);
}

// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { connectHermes, enrollGateway, qualifyMediaGateway } from "./helpers";

describe("stock media descriptor admission", () => {
  it("advertises media after exact qualification, including a repeated hello", async () => {
    const gateway = await enrollGateway();
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    const hello = { type: "hello", platform: "relay", botId: "" };
    try {
      hermes.send(hello);
      expect(await hermes.next()).not.toMatchObject({
        descriptor: { supported_ops: expect.arrayContaining(["send_media"]) },
      });
      await qualifyMediaGateway(gateway);
      hermes.send(hello);
      expect(await hermes.next()).toMatchObject({
        descriptor: { supported_ops: expect.arrayContaining(["send_media"]) },
      });
    } finally {
      hermes.close();
    }
  });

  it.each(["disabled", "qualification", "generation"] as const)(
    "keeps stock media unavailable for %s authority",
    async (failure) => {
      const gateway = await enrollGateway();
      await qualifyMediaGateway(gateway);
      await runInDurableObject(gateway.stub, (instance, state) => {
        if (failure === "generation") {
          state.storage.sql.exec(
            "UPDATE media_admission_epochs SET gateway_generation=?",
            crypto.randomUUID(),
          );
        } else {
          const instanceEnv = Reflect.get(instance, "env");
          Reflect.set(instance, "env", {
            ...instanceEnv,
            ...(failure === "disabled"
              ? { HERMES_PRIVATE_MEDIA_ENABLED: "false" }
              : { HERMES_MEDIA_QUALIFICATION_ID: "different-qualification" }),
          });
        }
      });
      const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
      try {
        hermes.send({ type: "hello", platform: "relay", botId: "" });
        expect(await hermes.next()).not.toMatchObject({
          descriptor: { supported_ops: expect.arrayContaining(["send_media"]) },
        });
      } finally {
        hermes.close();
      }
    },
  );
});

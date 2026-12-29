// SPDX-License-Identifier: MIT
import { runInDurableObject, env } from "cloudflare:test";
import { enrollGateway, type EnrolledGateway } from "./helpers";
import type { CloudPlanEnforcement } from "../src/types";

type CloudOwner = DurableObjectStub<import("../src/gateway-relay").GatewayRelay> | DurableObjectStub<import("../src/relay-account").RelayAccount>;
/** Change only the captured deployment setting, through the existing test seam. */
export async function setCloudMode(stub: CloudOwner, mode: CloudPlanEnforcement | undefined) {
  await runInDurableObject(stub, instance => {
    const next = { ...Reflect.get(instance, "env"), CLOUD_PLAN_ENFORCEMENT: mode };
    Reflect.set(instance, "env", next);
    Reflect.set(instance, "cloudBudgetValue", null);
    const mailbox = Reflect.get(instance, "mailboxPersonalityValue");
    if (mailbox) Reflect.set(mailbox, "mailboxTransport", null);
  });
}
export async function enrollOnGateway(...args: Parameters<typeof enrollGateway>): Promise<EnrolledGateway> {
  const gateway = await enrollGateway(...args);
  await setCloudMode(gateway.stub, "on");
  await setCloudMode(env.RELAY_ACCOUNT.getByName(gateway.accountId), "on");
  return gateway;
}

// SPDX-License-Identifier: MIT
import { describe, expect, it } from "vitest";
import { env, runInDurableObject } from "cloudflare:test";
import { enrollGateway } from "./helpers";
import {
  assertMediaAbsenceAuthority,
  validMediaAbsenceAuthority,
} from "../src/media-inventory-qualification";

const epoch = "11111111-1111-4111-8111-111111111111";

describe("media inventory qualification", () => {
  it("requires exact private RPC qualification and rejects conflicting replay", async () => {
    const gateway = await enrollGateway();
    await runInDurableObject(gateway.stub, (instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM media_admission_epochs",
      ).one().count).toBe(0);
      const admission = Reflect.get(instance, "ensureMediaAdmission");
      const lifecycle = Reflect.get(instance, "meta").call(instance);
      return expect(admission.call(instance, lifecycle)).rejects.toThrow("media_unavailable");
    });
    const input = {
      ...gateway.access,
      mediaAdmissionEpoch: crypto.randomUUID(),
      qualificationId: "synthetic-workerd-r2-v1",
      inventoryBaselineId: "synthetic-test-fresh-namespace-v1",
    };
    expect(await gateway.stub.qualifyMediaInventory({ ...input,
      inventoryBaselineId: "wrong-baseline",
    })).toBe(false);
    expect(await gateway.stub.qualifyMediaInventory(input)).toBe(true);
    expect(await gateway.stub.qualifyMediaInventory(input)).toBe(true);
    expect(await gateway.stub.qualifyMediaInventory({ ...input,
      mediaAdmissionEpoch: crypto.randomUUID(),
    })).toBe(false);
    expect(await gateway.stub.qualifyMediaInventory({ ...input,
      gatewayGeneration: crypto.randomUUID(),
    })).toBe(false);
    await runInDurableObject(env.RELAY_ACCOUNT.getByName(gateway.accountId), (_instance, state) => {
      expect(state.storage.sql.exec(
        `SELECT media_admission_epoch,media_qualification_id FROM reservations
         WHERE gateway_id=? AND gateway_generation=?`,
        gateway.gatewayId, gateway.access.gatewayGeneration,
      ).one()).toEqual({
        media_admission_epoch: input.mediaAdmissionEpoch,
        media_qualification_id: input.qualificationId,
      });
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec(
        "SELECT epoch_id,qualification_id,inventory_baseline_id,admitted FROM media_admission_epochs",
      ).one()).toEqual({
        epoch_id: input.mediaAdmissionEpoch,
        qualification_id: input.qualificationId,
        inventory_baseline_id: input.inventoryBaselineId,
        admitted: 0,
      });
    });
  });

  it("accepts only exact qualified absence variants", () => {
    expect(validMediaAbsenceAuthority({
      type: "never_admitted",
      mediaAdmissionEpoch: epoch,
      qualificationId: "synthetic-test-r2-v1",
    })).toBe(true);
    expect(validMediaAbsenceAuthority({
      type: "qualified_inventory",
      mediaAdmissionEpoch: epoch,
      qualificationId: "synthetic-test-r2-v1",
      payloadObjectCount: 0,
      unresolvedWriterCount: 0,
      unresolvedControlCount: 0,
      retainedMarkerCount: 2,
      matchedMarkerCount: 2,
    })).toBe(true);
  });

  it.each([
    { type: "never_admitted", mediaAdmissionEpoch: epoch },
    {
      type: "never_admitted",
      mediaAdmissionEpoch: "not-a-uuid",
      qualificationId: "synthetic-test-r2-v1",
    },
    {
      type: "qualified_inventory",
      mediaAdmissionEpoch: epoch,
      qualificationId: "synthetic-test-r2-v1",
      payloadObjectCount: 0,
      unresolvedWriterCount: 1,
      unresolvedControlCount: 0,
      retainedMarkerCount: 0,
      matchedMarkerCount: 0,
    },
    {
      type: "qualified_inventory",
      mediaAdmissionEpoch: epoch,
      qualificationId: "synthetic-test-r2-v1",
      payloadObjectCount: 0,
      unresolvedWriterCount: 0,
      unresolvedControlCount: 0,
      retainedMarkerCount: 1,
      matchedMarkerCount: 0,
    },
    {
      type: "qualified_inventory",
      mediaAdmissionEpoch: epoch,
      qualificationId: "synthetic-test-r2-v1",
      payloadObjectCount: 0,
      unresolvedWriterCount: 0,
      unresolvedControlCount: 0,
      retainedMarkerCount: 0,
      matchedMarkerCount: 0,
      futureField: true,
    },
  ])("rejects unqualified, mismatched, or future shapes", (candidate) => {
    expect(validMediaAbsenceAuthority(candidate)).toBe(false);
    expect(() => assertMediaAbsenceAuthority(candidate))
      .toThrowError("invalid_media_absence_authority");
  });
});

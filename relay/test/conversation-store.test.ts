// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { ConversationStore } from "../src/conversation-store";
import { enrollGateway } from "./helpers";

describe("conversation storage", () => {
  it("creates more than 32 identities without spending physical channels", async () => {
    const gateway = await enrollGateway();
    const root = await gateway.stub.createChannel({ ...gateway.access, displayName: "Root" });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const sql = state.storage.sql;
      expect(sql.exec<{ version: number }>("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version).toBe(19);
      const store = new ConversationStore(sql);
      for (let n = 0; n < 40; n++) state.storage.transactionSync(() => store.create({ id: crypto.randomUUID(),root:root.channelId,origin:"user",now:Date.now() }));
      expect(sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM channels").one().n).toBe(1);
      expect(sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM relay_conversations").one().n).toBe(41);
      expect(store.physical(root.channelId)?.thread_id).toBeNull();
    });
  });

  it("pins message IDs to their root, including legacy admissions", async () => {
    const gateway = await enrollGateway();
    const root = await gateway.stub.createChannel({ ...gateway.access, displayName: "Root" });
    await gateway.stub.submitUserMessage({ ...gateway.access, channelId:root.channelId, clientMessageId:"root-wide-id",text:"one" });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const store = new ConversationStore(state.storage.sql);
      const conversation = store.create({ id:crypto.randomUUID(),root:root.channelId,origin:"user",now:Date.now() });
      expect(() => store.assertRootMessageIdentityAvailable(root.channelId,conversation.conversation_id,"root-wide-id")).toThrow("idempotency_conflict");
      expect(() => store.assertRootMessageIdentityAvailable(root.channelId,root.channelId,"root-wide-id")).not.toThrow();
      expect(() => store.assertRootMessageIdentityAvailable(crypto.randomUUID(),conversation.conversation_id,"root-wide-id")).not.toThrow();
    });
  });

  it("keeps a tombstone and the shared root after delete", async () => {
    const gateway = await enrollGateway();
    const root = await gateway.stub.createChannel({ ...gateway.access, displayName: "Root" });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const store = new ConversationStore(state.storage.sql);
      const id = crypto.randomUUID();
      store.create({ id,root:root.channelId,origin:"user",title:"Private title",now:10 });
      const deleted = store.tombstone(root.channelId,id,1,20);
      expect(deleted.title).toBeNull();
      expect(store.route(root.channelId,id)?.deleted_at).toBe(20);
      expect(() => store.create({ id,root:root.channelId,origin:"user",now:30 })).toThrow("conversation_deleted");
      expect(state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM channels").one().n).toBe(1);
    });
  });
});


it("attributes only an empty stock-created conversation to its first cron delivery",async () => {
  const gateway=await enrollGateway();const root=await gateway.stub.createChannel({...gateway.access,displayName:"Root"});
  await runInDurableObject(gateway.stub,(_instance,state)=>state.storage.transactionSync(()=>{
    const store=new ConversationStore(state.storage.sql,state.storage.kv);
    const agent=store.create({id:crypto.randomUUID(),root:root.channelId,origin:"agent_thread",now:10});
    const user=store.create({id:crypto.randomUUID(),root:root.channelId,origin:"user",now:10});
    store.attributeFirstCronDelivery(agent.conversation_id,"daily-brief",20);
    expect(store.get(agent.conversation_id)).toMatchObject({origin:"cron",job_id:"daily-brief",parent_conversation_id:null,revision:2});
    for(const id of [root.channelId,user.conversation_id]) store.attributeFirstCronDelivery(id,"flat-job",20);
    expect(store.get(root.channelId)?.origin).toBe("legacy");expect(store.get(user.conversation_id)?.origin).toBe("user");
  }));
});

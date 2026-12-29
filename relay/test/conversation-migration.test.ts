// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { ConversationStore } from "../src/conversation-store";
import { downgradeConversationFixture } from "./retained-history-legacy-fixture";
import { enrollGateway } from "./helpers";

describe("relay SQL migration 19", () => {
  it("keeps legacy routes, ciphertext and receipt keys, and rolls back failed upgrades",async () => {
    const gateway=await enrollGateway();
    const root=await gateway.stub.createChannel({...gateway.access,displayName:"Legacy root"});
    const child=crypto.randomUUID();
    await runInDurableObject(gateway.stub,(_instance,state) => state.storage.transactionSync(() => {
      state.storage.sql.exec(`INSERT INTO channels(channel_id,display_name,ordinal,archived,home,created_at,revision,parent_channel_id,connector_initial_name,connector_title_owned,root_routing_mode)
        VALUES(?,'Child title',2,0,0,123,7,?,'Child title',1,'group')`,child,root.channelId);
      new ConversationStore(state.storage.sql,state.storage.kv).backfillPhysical(child);
    }));
    await gateway.stub.submitUserMessage({...gateway.access,channelId:root.channelId,clientMessageId:"legacy-root-message",text:"root history"});
    await gateway.stub.submitUserMessage({...gateway.access,channelId:child,clientMessageId:"legacy-child-message",text:"child history"});
    await runInDurableObject(gateway.stub,(instance,state) => {
      const sql=state.storage.sql;
      const retained=()=>Object.fromEntries(["messages","inbound_queue","app_events","user_submissions","event_recipients"].map(name => [name,sql.exec(`SELECT * FROM ${name}`).toArray()]));
      const before=retained();
      state.storage.transactionSync(() => downgradeConversationFixture(sql));
      expect(sql.exec("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version).toBe(18);
      sql.exec("CREATE TRIGGER refuse_v19 BEFORE INSERT ON _sql_schema_migrations WHEN NEW.version=19 BEGIN SELECT RAISE(ABORT,'synthetic_v19_refused'); END");
      try {
        expect(()=>instance.testRunMigrations()).toThrow("synthetic_v19_refused");
        expect(sql.exec("SELECT 1 FROM sqlite_master WHERE name='relay_conversations'").toArray()).toEqual([]);
        expect(sql.exec("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version).toBe(18);
        expect(retained()).toEqual(before);
      } finally { sql.exec("DROP TRIGGER refuse_v19"); }
      instance.testRunMigrations();
      expect(retained()).toEqual(before);
      const store=new ConversationStore(sql);
      expect(store.get(root.channelId)).toMatchObject({conversation_id:root.channelId,root_channel_id:root.channelId,thread_id:null,legacy_channel_id:root.channelId,title:"Legacy root"});
      expect(store.get(child)).toMatchObject({conversation_id:child,root_channel_id:root.channelId,thread_id:child,legacy_channel_id:child,parent_conversation_id:root.channelId,
        title:"Child title",created_at:123,connector_initial_title:"Child title",connector_title_owned:1,revision:7});
    });
    expect(await gateway.stub.testReadMessageContent({access:gateway.access,channelId:root.channelId,messageId:"legacy-root-message"})).toBe("root history");
    expect(await gateway.stub.testReadMessageContent({access:gateway.access,channelId:child,messageId:"legacy-child-message"})).toBe("child history");
  });
});

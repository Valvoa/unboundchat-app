// SPDX-License-Identifier: MIT
import { readFileSync,readdirSync } from "node:fs";
import { scanSources,prepareManifest,normalizeSql,identity,retainedTables,type Pin } from "../tool/retention-sql-manifest";
import { expect,it,vi } from "vitest";
import ts from "typescript";
import registry from "./retention-query-plan-registry.json";
import manifest from "./retention-sql-manifest.json";
import { sourceStatements,uncoveredStatements,matchesStatement } from "./retention-source-coverage";

function readSources():Record<string,string> {
  return Object.fromEntries(readdirSync("src",{recursive:true,withFileTypes:true})
    .filter(entry=>entry.isFile() && entry.name.endsWith(".ts"))
    .map(entry=>{const path=`${entry.parentPath}/${entry.name}`;return [path,readFileSync(path,"utf8")];}));
}

// Share the immutable scan: each mutation below still scans every source file.
const baselineSources=readSources(),baselinePins=scanSources(baselineSources);

it("pins current SQL forms, including every expression inside dynamic templates",()=>{
  const current=scanSources(baselineSources);
  prepareManifest(current,manifest as Pin[]);
  expect(current,"run bun tool/retention-sql-manifest.ts --write after reviewing SQL changes").toEqual(manifest);
  expect(current.length).toBeGreaterThan(600);
});
it("compares the current source and concrete table variants with executed statements",()=>{
  expect(uncoveredStatements(registry.map(row=>row.statement))).toEqual([]);
});
it("detects one missing dynamic table form, even when sibling tables are exercised",()=>{
  const partial=registry.filter(row=>!row.statement.includes("SELECT 1 FROM app_control_actions r WHERE r.rowid=?"));
  expect(uncoveredStatements(partial.map(row=>row.statement)).some(row=>row.site.includes("evictReceipt[app_control_actions]"))).toBe(true);
});

it("detects a missing global query even when its channel form still runs",()=>{
  const partial=registry.filter(row=>!row.statement.replace(/\s/g,"").includes("SELECTsequenceFROMapp_eventsWHEREsequence>?ORDERBYsequenceLIMIT?"));
  expect(uncoveredStatements(partial.map(row=>row.statement)).some(row=>row.owner==="catchUpEvents" && row.form.startsWith("`SELECT sequence"))).toBe(true);
});

it("includes the lazy quota-guard catalog read after a quoted regular expression",()=>{
  expect(sourceStatements().some(row=>row.owner==="ensureRetentionGuards" && row.form.includes("SELECT name,sql FROM sqlite_master"))).toBe(true);
});

it("scans new paths by table, resolves imported constants, and preserves identity across moves",()=>{
  const sources={
    "src/constants.ts":"export const ROWS = 80;",
    "src/new/location.ts":'import { ROWS } from "../constants"; export function sweep() { return `DELETE FROM retention_future WHERE rowid IN (SELECT rowid FROM retention_future LIMIT ${ROWS})`; }',
  };
  const before=scanSources(sources);
  expect(before).toHaveLength(1);
  expect(before[0]!.kind==="statement" && before[0]!.holes[0]!.dependencies).toEqual([{name:"ROWS",text:"80"}]);
  const moved=scanSources({"src/constants.ts":sources["src/constants.ts"],"src/elsewhere/moved.ts":sources["src/new/location.ts"]});
  expect(moved.map(identity)).toEqual(before.map(identity));
  expect(moved.map(pin=>pin.hash)).toEqual(before.map(pin=>pin.hash));
  expect(scanSources({...sources,"src/constants.ts":"export const ROWS = 81;"})[0]!.hash).not.toBe(before[0]!.hash);
  expect(scanSources({...sources,"src/constants.ts":"export const ROWS = 80; // unrelated"})[0]!.hash).toBe(before[0]!.hash);
});

it("requires an explicit reason for unresolved holes and ignores unrelated tables",()=>{
  expect(()=>scanSources({"src/new.ts":'function sweep(table:string) { return `DELETE FROM ${table}`; }'})).toThrow("unresolved SQL hole sweep:table");
  expect(()=>scanSources({"src/new.ts":'function sweep() { let predicate="1"; predicate="0"; return `DELETE FROM messages WHERE ${predicate}`; }'})).toThrow("unresolved SQL hole sweep:predicate");
  expect(scanSources({"src/new.ts":'function sweep() { return "SELECT * FROM unrelated_table"; }'})).toEqual([]);
});

it("covers index/trigger targets and qualified, quoted table names",()=>{
  for(const sql of [
    'CREATE INDEX future_index ON retention_future(id)',
    'CREATE TRIGGER future_guard BEFORE DELETE ON retention_future BEGIN SELECT 1; END',
    'SELECT * FROM main."app_events"',
    'SELECT * FROM [main].[retention_future]',
  ]) expect(scanSources({"src/new.ts":`function sweep() { return ${JSON.stringify(sql)}; }`}),sql).toHaveLength(1);
});

it("pins the legacy helper call literal independently of statements",()=>{
  const source='function insertMediaWrite() { return "INSERT INTO media_object_writes VALUES(?)"; } function reclaimSettledMedia() { insertMediaWrite(null,null,null,null,"DELETE"); }';
  const before=scanSources({"src/old.ts":source});
  const after=scanSources({"src/new.ts":source.replace('"DELETE"','"ROTATED"')});
  const changed=after.filter((pin,index)=>pin.hash!==before[index]!.hash);
  expect(changed).toHaveLength(1);
  expect(changed[0]!.kind).toBe("call-site-literal");
  expect(after.map(identity)).toEqual(before.map(identity));
});

it("resolves constants used as loop inventories instead of silently ignoring loop bindings",()=>{
  const source='const TABLES = ["messages"]; function sweep() { for(const table of TABLES) { const sql=`DELETE FROM ${table}`; } }';
  const pin=scanSources({"src/new.ts":source})[0]!;
  expect(pin.kind==="statement" && pin.holes[0]!.dependencies).toContainEqual({name:"TABLES",text:'["messages"]'});
  expect(scanSources({"src/new.ts":source.replace('["messages"]','["app_events"]')})[0]!.hash).not.toBe(pin.hash);
});

it("includes comment-prefixed SQL and SQL supplied by a module constant hole",()=>{
  const pins=scanSources({"src/new.ts":'const QUERY = `SELECT 1 FROM messages`; function read() { return `${QUERY} LIMIT 1`; } function sweep() { return `/* bounded */ DELETE FROM retention_future`; }'});
  expect(pins.map(pin=>pin.owner).sort()).toEqual(["module:QUERY","read","sweep"]);
});

it("keeps the table scope aligned with the query-plan retained-table inventory",()=>{
  const inventory=/const history=new Set\(\[([\s\S]*?)\]\)/.exec(readFileSync("test/retention-query-plans.ts","utf8"))![1]!;
  for(const match of inventory.matchAll(/"([a-z_]+)"/g)) {
    expect(match[1]!.startsWith("retention_") || retainedTables.includes(match[1]!),match[1]).toBe(true);
  }
});

it("rejects wake MIN to MAX even during manifest regeneration",()=>{
  const sources={...baselineSources};
  const path=Object.keys(sources).find(path=>sources[path]!.includes("due=MIN(due,?)"))!;
  expect(path).toBeDefined();
  sources[path]=sources[path]!.replace("due=MIN(due,?)","due=MAX(due,?)");
  expect(()=>prepareManifest(scanSources(sources),manifest as Pin[])).toThrow(/statement .*wake.*(?:lost|needs) replay evidence/);
});
it("rejects a new in-scope statement without replay evidence",()=>{
  const sources={...baselineSources,"src/new-retention.ts":'function newRetentionProbe() { return "SELECT message_id FROM messages LIMIT 7"; }'};
  expect(()=>prepareManifest(scanSources(sources),manifest as Pin[])).toThrow(/statement .*newRetentionProbe.*needs replay evidence/);
});

const constructionEdits=[
  ["nextPressureTransition","src/retention-cleanup.ts",'"media_links", "devices"].map','"media_links", "messages"].map','SELECT expires_at AS due FROM ${…} WHERE expires_at>? ORDER BY expires_at LIMIT 1'],
  ["purgeExpiredRowsThrottled","src/gateway-relay.ts",'"push_dispatches", "push_deliveries", "devices"].some','"push_dispatches", "push_deliveries", "messages"].some','SELECT expires_at FROM ${…} ORDER BY expires_at LIMIT 1'],
  ["drainDeletedChannels","src/retention-cleanup.ts",'const remains = ["app_events", "inbound_queue", ...tables]','const remains = ["messages", "inbound_queue", ...tables]','SELECT 1 FROM ${…} r WHERE r.channel_id=? ${…} LIMIT 1'],
  ["legacyOperationalRowsPresent","src/gateway-relay.ts",'["device_push_registrations", "token"],','["device_push_registrations", "credential"],','SELECT 1 AS present FROM ${…} WHERE ${…}_format_version = 1 LIMIT 1'],
  ["cloudAuthenticatedExpiry","src/grants/cloud-history-schema.ts",'predicate = "event_id=?"','predicate = "message_id=?"','SELECT aad_expires_at,expires_at,created_at FROM ${…} WHERE ${…}'],
];
for(const [owner,path,before,after,sql] of constructionEdits) it(`pins construction source for ${owner}`,()=>{
  const sources={...baselineSources},original=baselinePins;
  expect(sources[path!]!.split(before!)).toHaveLength(2);
  sources[path!]=sources[path!]!.replace(before!,after!);
  const updated=scanSources(sources);
  expect(updated.map(identity)).toEqual(original.map(identity));
  const changed=updated.filter((pin,index)=>pin.hash!==original[index]!.hash);
  expect(changed.map(pin=>pin.owner)).toEqual([owner]);
  expect(changed[0]!.kind==="statement" && changed[0]!.sql).toBe(sql);
});

it("pins the whole function when an allowlisted runtime input cannot be traced",()=>{
  const source='function cleanupMetadataGuard(channel:string) { check(1); return `SELECT * FROM messages WHERE channel_id=${channel}`; }';
  const before=scanSources({"src/runtime.ts":source});
  const after=scanSources({"src/runtime.ts":source.replace("check(1)","check(2)")});
  expect(after[0]!.hash).not.toBe(before[0]!.hash);
  expect(before[0]!.kind==="statement" && before[0]!.holes[0]!.reason).toContain("whole enclosing function body is pinned");
});
it("requires exact, reasoned no-replay exceptions and retains replay debt on removal",()=>{
  const pins=scanSources({"src/new.ts":'function probe() { return "SELECT * FROM messages"; }'});
  expect(()=>prepareManifest(pins,[])).toThrow("needs replay evidence");
  const reviewed=structuredClone(pins);
  if(reviewed[0]!.kind!=="statement") throw new Error("expected SQL statement");
  reviewed[0]!.noReplayNeeded="Read-only application lookup, outside housekeeping replay.";
  expect(prepareManifest(structuredClone(pins),reviewed)).toEqual(reviewed);
  reviewed[0]!.noReplayNeeded=" ";
  expect(()=>prepareManifest(structuredClone(pins),reviewed)).toThrow("needs replay evidence");
  delete reviewed[0]!.noReplayNeeded;
  reviewed[0]!.registryReplay=true;
  expect(()=>prepareManifest([],reviewed)).toThrow("lost replay evidence");
});

it("pins later writes to callback parameters as well as their inventories",()=>{
  const source='function nextPressureTransition() { return ["devices"].map(table => { table="app_events"; return `SELECT expires_at FROM ${table}`; }); }';
  const before=scanSources({"src/callback.ts":source});
  const after=scanSources({"src/callback.ts":source.replace('table="app_events"','table="messages"')});
  expect(after).toHaveLength(1);
  expect(after[0]!.hash).not.toBe(before[0]!.hash);
});

for(const [shape,expression] of [
  ["dynamic UPDATE",'`UPDATE ${table} SET expires_at=0`'],
  ["dynamic INSERT",'`INSERT INTO ${table} (expires_at) VALUES(0)`'],
  ["dynamic DELETE",'`DELETE FROM ${table} WHERE expires_at=0`'],
  ["CTE",'`WITH due AS (SELECT * FROM ${table} WHERE expires_at=0) DELETE FROM messages WHERE rowid IN (SELECT rowid FROM due)`'],
  ["multiple statements",'"PRAGMA foreign_keys=ON; DELETE FROM messages WHERE expires_at=0"'],
  ["concatenation",'"UP" + "DATE " + table + " SET expires_at=0"'],
  ["constant prefix concatenation",'head + "DATE " + table + " SET expires_at=0"'],
  ["joined array",'["UP", "DATE ", table, " SET expires_at=0"].join("")'],
  ["array joined later",'chunks.join("")'],
] as const) it(`scans complete ${shape} constructions`,()=>{
  const source=`function probe(){const table="messages";const head="UP";const chunks=["UP", "DATE ", table, " SET expires_at=0"];return ${expression};}`;
  const pins=scanSources({"src/probe.ts":source});
  expect(pins.some(pin=>pin.kind==="statement" && /expires_at(?:=0|\))/.test(pin.sql))).toBe(true);
  const updated=scanSources({"src/probe.ts":source.replaceAll("expires_at=0","expires_at=1").replace("VALUES(0)","VALUES(1)")});
  expect(updated.map(pin=>pin.hash)).not.toEqual(pins.map(pin=>pin.hash));
});

for(const disposition of ["registryReplay","noReplayNeeded"] as const) it(`invalidates ${disposition} on construction changes`,()=>{
  const source='function probe(){const table="messages";return `DELETE FROM ${table}`;}';
  const before=scanSources({"src/probe.ts":source});
  if(before[0]!.kind!=="statement") throw new Error("expected statement");
  if(disposition==="registryReplay") before[0]!.registryReplay=true;
  else before[0]!.noReplayNeeded="Reviewed fixture exclusion for this construction.";
  const after=scanSources({"src/probe.ts":source.replace('table="messages"','table="app_events"')});
  expect(()=>prepareManifest(after,before)).toThrow("needs replay evidence");
  expect(()=>prepareManifest([],before)).toThrow("lost replay evidence");
});

it("invalidates replay on the live deadline inventory edit and derives its new variant",()=>{
  const sources={...baselineSources};
  sources["src/retention-cleanup.ts"]=sources["src/retention-cleanup.ts"]!.replace('"media_links", "devices"].map','"media_links", "messages"].map');
  const updated=scanSources(sources);
  expect(()=>prepareManifest(updated,manifest as Pin[])).toThrow(/nextPressureTransition.*needs replay evidence/);
  const row=updated.find(pin=>pin.kind==="statement" && pin.owner==="nextPressureTransition" && pin.sql.startsWith("SELECT expires_at AS due"))!;
  if(row.kind!=="statement") throw new Error("expected statement");
  row.registryReplay=true;
  expect(uncoveredStatements(registry.map(row=>row.statement),[row]).some(row=>row.site.includes("[messages]"))).toBe(true);
});

it("pins the operator shortening predicate and the cloud reconciliation update",()=>{
  for(const [path,owner] of [["src/gateway-relay.ts","operatorExpireNow"],["src/grants/cloud-history.ts","reconcileCloudHistory"]]) {
    expect(baselinePins.some(pin=>pin.kind==="statement" && pin.owner===owner && pin.sql.startsWith("UPDATE ${…}")),path).toBe(true);
  }
  const sources={...baselineSources};
  sources["src/gateway-relay.ts"]=sources["src/gateway-relay.ts"]!.replace('UPDATE ${table} SET expires_at=? WHERE expires_at>?','UPDATE ${table} SET expires_at=? WHERE expires_at<?');
  expect(()=>prepareManifest(scanSources(sources),manifest as Pin[])).toThrow(/operatorExpireNow.*needs replay evidence/);
});

it("does not reuse a substring or changed quoted value as replay evidence",()=>{
  expect(matchesStatement({parts:["DELETE FROM messages WHERE state='a b'"]},"DELETE FROM messages WHERE state='ab'")).toBe(false);
  expect(matchesStatement({parts:["SELECT message_id FROM messages"]},"SELECT message_ id FROM messages")).toBe(false);
  expect(matchesStatement({parts:["DELETE FROM messages"]},"DELETE FROM messages WHERE expires_at<0")).toBe(false);
  expect(matchesStatement({parts:["SELECT "," FROM messages"]},"EXPLAIN SELECT 1 FROM messages")).toBe(false);
});

it("requires boundaries even for the reviewed correlated fragment",()=>{
  expect(matchesStatement({parts:["SELECT 1 FROM messages"],fragment:true},"SELECT EXISTS (SELECT 1 FROM messages)")).toBe(true);
  expect(matchesStatement({parts:["SELECT 1 FROM messages"],fragment:true},"SELECT EXISTS (SELECT 1 FROM messages WHERE expires_at<0)")).toBe(false);
});

it("pins composed construction sources even when their resulting SQL is unchanged",()=>{
  const source='function probe(){const head="UP";return head + "DATE messages SET expires_at=0";}';
  const before=scanSources({"src/probe.ts":source});
  const after=scanSources({"src/probe.ts":source.replace('head="UP"','head="U"+"P"')});
  expect(before).toHaveLength(1);
  expect(after.map(identity)).toEqual(before.map(identity));
  expect(after[0]!.hash).not.toBe(before[0]!.hash);
});

it("rejects mutable SQL joins and pins mutations to template inventories",()=>{
  const joined='function probe(){const chunks=["UPDATE messages SET expires_at=0"];chunks.push(" WHERE expires_at>0");return chunks.join("");}';
  expect(()=>scanSources({"src/probe.ts":joined})).toThrow("mutable SQL array construction");
  const source='function probe(){const tables=["messages"];tables.push("app_events");for(const table of tables) use(`DELETE FROM ${table}`);}';
  const before=scanSources({"src/probe.ts":source});
  const after=scanSources({"src/probe.ts":source.replace('push("app_events")','push("inbound_queue")')});
  expect(after[0]!.hash).not.toBe(before[0]!.hash);
});

it("preserves SQL line-comment boundaries in pins and replay evidence",()=>{
  const before="SELECT message_id FROM messages -- guard\nWHERE expires_at=0";
  const after="SELECT message_id FROM messages -- guard WHERE\nexpires_at=0";
  expect(normalizeSql(before)).not.toBe(normalizeSql(after));
  expect(matchesStatement({parts:[before]},after)).toBe(false);
});

// Attempt 8 adversarial pass: recognition, scope, resolution, evidence binding.
for(const [shape,body] of [
  ["append", 'let q="DELETE FROM messages";q+=" WHERE expires_at<0";run(q);'],
  ["assignment", 'let q="DELETE FROM messages";q=q+" WHERE expires_at<0";run(q);'],
  ["template", 'let q="DELETE FROM messages";q=`${q} WHERE expires_at<0`;run(q);'],
  ["concat", 'const q="DELETE FROM ".concat("messages", " WHERE expires_at<0");run(q);'],
  ["join", 'const q=["DELETE FROM messages", "WHERE expires_at<0"].join(" ");run(q);'],
  ["branch", 'let q="DELETE FROM messages";if(flag)q+=" WHERE expires_at<0";run(q);'],
  ["split append", 'let q="DEL";q+="ETE FROM messages WHERE expires_at<0";run(q);'],
] as const) it(`attempt8 binds ${shape} to evidence`,()=>{
  const source=`function probe(flag=true){${body}}`;
  const before=scanSources({"src/probe.ts":source});
  const after=scanSources({"src/probe.ts":source.replace("expires_at<0","expires_at>0")});
  expect(before.length).toBeGreaterThan(0);
  for(const disposition of ["registryReplay","noReplayNeeded"] as const){
    const reviewed=structuredClone(before);
    for(const pin of reviewed) if(pin.kind==="statement") {
      if(disposition==="registryReplay")pin.registryReplay=true;
      else pin.noReplayNeeded="Reviewed synthetic construction.";
    }
    expect(()=>prepareManifest(structuredClone(after),reviewed)).toThrow(/replay evidence/);
  }
});
for(const sql of [
  "SELECT * FROM /* scope */ messages",
  "SELECT * FROM unrelated JOIN -- scope\n messages USING(id)",
  "UPDATE /* scope */ messages SET expires_at=0",
  "INSERT INTO /* scope */ messages VALUES(1,0)",
  "CREATE TABLE /* scope */ retention_future(id)",
  "CREATE INDEX future_idx ON /* scope */ messages(expires_at)",
  "UPDATE OR REPLACE messages SET expires_at=0",
  "EXPLAIN QUERY PLAN SELECT * FROM messages",
]) it(`attempt8 recognizes ${sql}`,()=>{
  expect(scanSources({"src/probe.ts":`function probe(){return ${JSON.stringify(sql)};}`})).toHaveLength(1);
});
it("attempt8 requires dynamic DDL hole reasons",()=>{
  expect(()=>scanSources({"src/probe.ts":'function probe(table:string){return `CREATE TABLE ${table}(id)`;}'})).toThrow("unresolved SQL hole");
});
it("attempt8 binds branch selectors and imported suffix dependencies",()=>{
  const source='import { tail } from "./tail";function probe(flag=true){let q="DELETE FROM messages";if(flag)q+=tail;run(q);}';
  const sources={"src/probe.ts":source,"src/tail.ts":'export const tail=" WHERE expires_at<0";'};
  const before=scanSources(sources);
  for(const changed of [
    {...sources,"src/probe.ts":source.replace("if(flag)","if(!flag)")},
    {...sources,"src/tail.ts":sources["src/tail.ts"].replace("<0",">0")},
  ]) expect(scanSources(changed).map(pin=>pin.hash)).not.toEqual(before.map(pin=>pin.hash));
});
it("attempt8 preserves quoted comment markers and evidence boundaries",()=>{
  const sql="SELECT '/* not comment */ -- value' FROM /* real */ messages";
  expect(scanSources({"src/probe.ts":`function probe(){return ${JSON.stringify(sql)};}`})).toHaveLength(1);
  expect(matchesStatement({parts:[sql]},sql.replace("-- value","-- changed"))).toBe(false);
});
it("attempt8 binds conditional expression selectors",()=>{
  const source='function probe(flag=true){const q=flag?"DELETE FROM messages WHERE expires_at<0":"DELETE FROM messages WHERE expires_at>0";run(q);}';
  expect(scanSources({"src/probe.ts":source.replace("q=flag?","q=!flag?")}).map(pin=>pin.hash)).not.toEqual(scanSources({"src/probe.ts":source}).map(pin=>pin.hash));
});

it("does not trace method dependencies for non-SQL arithmetic",()=>{
  const source='class Counter { heavy(){ return this.other(); } other(){ return 1; } total(){ return this.heavy() + this.heavy() + 1; } }';
  const file=ts.createSourceFile("fixture.ts",source,ts.ScriptTarget.Latest,true);
  const method=(file.statements[0] as ts.ClassDeclaration).members[0]!;
  const prototype=Object.getPrototypeOf(method) as ts.Node;
  const original=prototype.getText;
  const traced:string[]=[];
  const spy=vi.spyOn(prototype,"getText").mockImplementation(function(this:ts.Node,...args:Parameters<ts.Node["getText"]>) {
    if(ts.isMethodDeclaration(this)) traced.push(this.name.getText());
    return original.apply(this,args);
  });
  try {
    expect(scanSources({"src/counter.ts":source})).toEqual([]);
    expect(traced).toEqual([]);
  } finally {spy.mockRestore();}
});

it("finds imported SQL prefixes in concatenations and invalidates scan-local caches",()=>{
  const source='import { head as prefix } from "./prefix"; function probe(){return prefix + "DATE messages SET expires_at=0";}';
  const sources={"src/probe.ts":source,"src/prefix.ts":'export const head="UP";'};
  const before=scanSources(sources);
  expect(before.some(pin=>pin.kind==="statement" && pin.owner==="probe" && pin.sql==="UPDATE messages SET expires_at=0")).toBe(true);
  const changed={...sources,"src/prefix.ts":'export const head="U"+"P";'};
  const after=scanSources(changed);
  expect(after.map(identity)).toEqual(before.map(identity));
  expect(after.map(pin=>pin.hash)).not.toEqual(before.map(pin=>pin.hash));
  expect(scanSources(sources)).toEqual(before);
  expect(scanSources({...sources,"src/prefix.ts":'export const head="not SQL";'})).toEqual([]);
});

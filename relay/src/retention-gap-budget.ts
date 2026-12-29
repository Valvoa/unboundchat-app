// SPDX-License-Identifier: MIT
import { MAX_GAP_BYTES } from "./retained-limits";
// SQL history leaves a fixed slice of the gateway envelope for loss evidence.
// Charge keys, JSON values and record overhead, even after a tree is detached.
const KEY = "retention-gap-budget:v1";
const PREFIX = "retention-gap:v1:";
const encoder = new TextEncoder();
type Meter = { bytes:number; cursor:string; phase:"count"|"prune"|"garbage"|"ready" };
export class GapBudget {
  constructor(private readonly kv: SyncKvStorage, private readonly ceiling = MAX_GAP_BYTES) {
    if(kv.get(KEY)===undefined) kv.put(KEY,{bytes:0,cursor:"",phase:[...kv.list({prefix:PREFIX,limit:1})].length ? "count" : "ready"} satisfies Meter);
  }
  private state():Meter { return this.kv.get<Meter>(KEY)!; }
  private charge(key: string, value: unknown): number {
    return value === undefined ? 0 : 128 + encoder.encode(key+JSON.stringify(value)).byteLength;
  }
  used(): number { return this.state().bytes; }
  room(): boolean {
    const meter=this.state();
    // Reserve the other half for at most 3,200 missed-count identities,
    // frozen bucket metadata and GC queue pages. A split needs <64 KiB.
    return meter.phase==="ready" && meter.bytes < this.ceiling/2-65536;
  }
  put(key: string, value: unknown): void {
    const meter=this.state(), delta=this.charge(key,value)-this.charge(key,this.kv.get(key));
    if(meter.phase!=="count" || key<=meter.cursor) meter.bytes+=delta;
    if(meter.phase==="ready" && meter.bytes>this.ceiling-512 && delta>0) throw new Error("retention_gap_budget_exceeded");
    this.kv.put(key,value);
    this.kv.put(KEY,meter);
  }
  delete(key: string): void {
    const meter=this.state();
    if(meter.phase!=="count" || key<=meter.cursor) meter.bytes-=this.charge(key,this.kv.get(key));
    this.kv.delete(key);
    this.kv.put(KEY,meter);
  }
  migrating():boolean { return this.state().phase!=="ready"; }
  /** Old unmetered builds are counted in saved 80-record pages. If already
   * over budget, a second pass turns roots into saturated buckets and retires
   * their nodes. Roots sort before their own nodes, so no live root points at
   * a removed node. New exact evidence waits until this upgrade is complete. */
  drainMigration():void {
    let meter=this.state();
    if(meter.phase==="ready") return;
    const page=[...this.kv.list<unknown>({prefix:meter.phase==="garbage" ? PREFIX+"garbage:" : PREFIX,startAfter:meter.cursor,limit:80})];
    for(const [key,value] of page) {
      if(meter.phase==="count") meter.bytes+=this.charge(key,value);
      else if(typeof value==="object" && value!==null && "pending" in value && "reported" in value) {
        const root=value as {pending:unknown;reported:unknown;pendingSaturated?:boolean;reportedSaturated?:boolean};
        this.put(key,{pending:null,reported:null,pendingSaturated:root.pendingSaturated || root.pending!==null,
          reportedSaturated:root.reportedSaturated || root.reported!==null});
        meter=this.state();
      } else if(key!==PREFIX+"next") { this.delete(key); meter=this.state(); }
      meter.cursor=key;
      this.kv.put(KEY,meter);
    }
    if(page.length<80) {
      meter.cursor="";
      meter.phase=meter.phase==="count" && meter.bytes>this.ceiling-512 ? "prune" : meter.phase==="prune" ? "garbage" : "ready";
      this.kv.put(KEY,meter);
    }
  }
}

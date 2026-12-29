// SPDX-License-Identifier: MIT
import { GapBudget } from "./retention-gap-budget";
// Gap totals alone cannot subtract an ACK of a page read before eviction.
// A small B+ tree keeps exact sequence prefixes without rereading lost history.
// Pending and reported roots are separate: ACKing a frozen report cannot clear
// losses added after that report. SQL and synchronous KV share one transaction.
type Ref = { id: number; last: number; count: number };
type Range = [number,number];
type Node = { values: number[] } | { ranges: Range[] } | { children: Ref[] };
const ranges = (node: Exclude<Node,{children:Ref[]}>) => "values" in node ? node.values.map(value=>[value,value] as Range) : node.ranges;
type Index = { pending: Ref | null; reported: Ref | null; pendingSaturated?: boolean; reportedSaturated?: boolean };
const PREFIX = "retention-gap:v1:";
const WIDTH = 64;
const GC = PREFIX+"garbage:";

export class RetentionGapIndex {
  private readonly budget: GapBudget;
  constructor(private readonly kv: SyncKvStorage, ceiling?: number) { this.budget=new GapBudget(kv,ceiling); }
  private key(device: string, generation: string, channel: string): string {
    return `${PREFIX}index:${device}:${generation}:${channel}:`;
  }
  private read(key: string, ref: Ref): Node {
    const node = this.kv.get<Node>(key+ref.id);
    if (node === undefined) throw new Error("retention_gap_index_missing");
    return node;
  }
  private allocate(): number {
    const key = PREFIX+"next", next = (this.kv.get<number>(key) ?? 0)+1;
    if (!Number.isSafeInteger(next)) throw new Error("retention_gap_index_exhausted");
    this.budget.put(key,next);
    return next;
  }
  private write(key: string, index: Index, node: Node, id = this.allocate()): Ref {
    this.budget.put(key+id, node);
    return "children" in node ? { id, last: node.children.at(-1)!.last, count: node.children.reduce((sum,child)=>sum+child.count,0) }
      : {id,last:ranges(node).at(-1)![1],count:ranges(node).reduce((sum,[first,last])=>sum+last-first+1,0)};
  }
  private insert(key: string, index: Index, ref: Ref | null, sequence: number): Ref[] {
    if (ref === null) return [this.write(key,index,{ ranges:[[sequence,sequence]] })];
    const node = this.read(key,ref);
    if (!("children" in node)) {
      const ordered=[...ranges(node),[sequence,sequence] as Range].sort((a,b)=>a[0]-b[0]);
      const merged:Range[]=[];
      for(const range of ordered) {
        const previous=merged.at(-1);
        if(previous && range[0]<=previous[1]+1) previous[1]=Math.max(previous[1],range[1]);
        else merged.push([...range]);
      }
      if (merged.length<=WIDTH) return [this.write(key,index,{ranges:merged},ref.id)];
      const right = merged.splice(WIDTH/2);
      return [this.write(key,index,{ranges:merged},ref.id),this.write(key,index,{ ranges:right })];
    }
    let at = node.children.findIndex(child=>child.last>=sequence);
    if (at<0) at = node.children.length-1;
    node.children.splice(at,1,...this.insert(key,index,node.children[at]!,sequence));
    if (node.children.length<=WIDTH) return [this.write(key,index,node,ref.id)];
    const right = node.children.splice(WIDTH/2);
    return [this.write(key,index,node,ref.id),this.write(key,index,{ children:right })];
  }
  add(device: string, generation: string, channel: string, sequence: number): boolean {
    const key = this.key(device,generation,channel);
    const index = this.kv.get<Index>(key) ?? { pending:null, reported:null };
    // Match the shipped SQL counter's saturation. Do not accumulate invisible
    // bookkeeping beyond the maximum reportable count.
    if (index.pendingSaturated || !this.budget.room() || (index.pending?.count ?? 0)+(index.reported?.count ?? 0)>=1000000) {
      // A saturated bucket retains no per-sequence growth. Frozen reports keep
      // their own flag, so a later loss cannot be cleared by their ACK.
      index.pendingSaturated=true;
      this.budget.put(key,index);
      return false;
    }
    const roots = this.insert(key,index,index.pending,sequence);
    index.pending = roots.length===1 ? roots[0]! : this.write(key,index,{ children:roots });
    this.budget.put(key,index);
    return true;
  }
  freeze(device: string, generation: string, channel: string): void {
    const key = this.key(device,generation,channel), index = this.kv.get<Index>(key);
    if (index === undefined) return; // Shipped aggregates have no sequence evidence.
    if (index.reported !== null || index.reportedSaturated) throw new Error("retention_gap_report_already_frozen");
    index.reported = index.pending; index.pending = null;
    index.reportedSaturated=index.pendingSaturated; index.pendingSaturated=false;
    this.budget.put(key,index);
  }
  private discard(key: string, input: Ref[]): void {
    const refs = input.slice();
    if (refs.length===0) return;
    const queue = this.kv.get<{ head: number; tail: number }>(GC) ?? { head:0,tail:0 };
    while (refs.length>0) {
      const pageKey = GC+Math.floor(queue.tail/WIDTH), page = this.kv.get<{ key: string; ref: Ref }[]>(pageKey) ?? [];
      const batch = refs.splice(0,WIDTH-queue.tail%WIDTH);
      for (const ref of batch) page[queue.tail++%WIDTH] = { key,ref };
      this.budget.put(pageKey,page);
    }
    this.budget.put(GC,queue);
  }
  private trim(key: string, index: Index, ref: Ref | null, through: number): Ref | null {
    if (ref === null) return null;
    if (ref.last<=through) { this.discard(key,[ref]); return null; }
    const node = this.read(key,ref);
    if (!("children" in node)) return this.write(key,index,{ ranges:ranges(node).filter(([,last])=>last>through).map(([first,last])=>[Math.max(first,through+1),last]) },ref.id);
    const removed = node.children.filter(child=>child.last<=through);
    this.discard(key,removed);
    node.children = node.children.slice(removed.length);
    const first = this.trim(key,index,node.children[0]!,through);
    node.children.splice(0,1,...(first === null ? [] : [first]));
    return this.write(key,index,node,ref.id);
  }
  acknowledge(device: string, generation: string, channel: string, through: number, reportCovered: boolean): { pending: number; reported: number; saturated?: boolean; minimumPending?:number } {
    const key = this.key(device,generation,channel), index = this.kv.get<Index>(key);
    if (index === undefined) return { pending:0,reported:0 };
    const pending = index.pending?.count ?? 0, reported = index.reported?.count ?? 0;
    const saturatedReport=index.reportedSaturated;
    index.pending = this.trim(key,index,index.pending,through);
    index.reported = this.trim(key,index,index.reported,reportCovered ? Infinity : through);
    // Allocation IDs survive empty roots, so old garbage can never delete
    // evidence for a later loss in the same device/channel.
    if (through===Infinity) index.pendingSaturated=false;
    if (reportCovered || through===Infinity) index.reportedSaturated=false;
    if (index.pending===null && index.reported===null && !index.pendingSaturated && !index.reportedSaturated) this.budget.delete(key);
    else this.budget.put(key,index);
    return { pending:pending-(index.pending?.count ?? 0), reported:reported-(index.reported?.count ?? 0),
      ...(index.pendingSaturated || index.reportedSaturated ? {saturated:true} : {}),
      ...(saturatedReport && reportCovered && index.pending!==null ? {minimumPending:index.pending.count} : {}) };
  }
  forget(device: string, generation: string, channel: string): void {
    this.acknowledge(device,generation,channel,Infinity,true);
    this.budget.delete(this.key(device,generation,channel));
  }
  hasGarbage(): boolean { return this.budget.migrating() || this.kv.get(GC)!==undefined; }
  drainGarbage(): void {
    if(this.budget.migrating()) { this.budget.drainMigration(); return; }
    // Reclaim subtrees incrementally; ACK cost depends on tree height, never
    // on how many messages its cursor covers. Twenty nodes leave room for the
    // content cleanup's existing 200-row budget.
    for (let i=0;i<20;i++) {
      const queue = this.kv.get<{ head:number; tail:number }>(GC);
      if (queue === undefined) return;
      const pageKey = GC+Math.floor(queue.head/WIDTH), page = this.kv.get<{ key:string; ref:Ref }[]>(pageKey)!;
      const entry = page[queue.head++%WIDTH]!;
      const node = this.read(entry.key,entry.ref);
      this.budget.delete(entry.key+entry.ref.id);
      if (queue.head%WIDTH===0 || queue.head===queue.tail) this.budget.delete(pageKey);
      if (queue.head===queue.tail) this.budget.delete(GC); else this.budget.put(GC,queue);
      if ("children" in node) this.discard(entry.key,node.children);
    }
  }
}

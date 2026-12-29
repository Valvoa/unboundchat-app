// SPDX-License-Identifier: MIT
import { cleanupRemaining, spendCleanupRow } from "./retention-cleanup";
import { MAX_CHANNEL_RETAINED_RECEIPTS, MAX_RETAINED_RECEIPTS, CHANNEL_RANK_RESERVE, GATEWAY_RANK_RESERVE, retainedLimits, type RetainedLimits } from "./retained-limits";

const PREFIX = "retention-pressure:v1:";
const PAGE = 100;
const GENERATION = PREFIX+"generation:";
const GARBAGE = PREFIX+"garbage:";
type Generations = { rank:string;fresh:string;garbage:number;stopped?:boolean;values?:Record<string,unknown> };
type Garbage = {prefix:string;cursor:string;channel:string;preserveFresh?:boolean};
type Queue = {head:number;tail:number};
export type RetentionUsage = {bytes:number;events:number;receipts:number};
export const belowLowWater = (usage:RetentionUsage,limits:RetainedLimits=retainedLimits,global=false):boolean =>
  usage.bytes<=Math.floor((global ? limits.bytes : limits.channelBytes)*0.85) &&
  usage.events<=Math.floor((global ? limits.events : limits.channelEvents)*0.85) &&
  usage.receipts<=Math.floor((global ? limits.receipts : limits.channelReceipts)*0.85);

/** Only fixed-size queue headers and rank clocks share the pointer record.
 * IDs stay in bounded pages. This keeps every hot lookup to one KV record,
 * without a memory cache that could survive SQL/KV transaction rollback. */
export class RetentionPressure {
  constructor(private readonly kv:SyncKvStorage) {}
  private root(channel:string):string {return `${PREFIX}queue:${channel}:`;}
  private marker(channel:string):string {return `${PREFIX}due:${channel}`;}
  private namespace(channel:string,id:string|undefined):string {return id===undefined || id==="" ? this.root(channel) : `${PREFIX}pages:${id}:`;}
  private key(channel:string,kind:string,state:Generations|undefined):string {
    return this.namespace(channel,kind.startsWith("fresh:") ? state?.fresh : state?.rank)+kind;
  }
  private read<T>(channel:string,kind:string):{value:T|undefined;state:Generations|undefined;key:string} {
    const state=this.kv.get<Generations>(GENERATION+channel),key=this.key(channel,kind,state);
    if(state?.values!==undefined && Object.hasOwn(state.values,kind)) return {value:(state.values[kind] ?? undefined) as T|undefined,state,key};
    const value=this.kv.get<T>(key);
    // Adopt old headers individually. Never enumerate their physical pages.
    if(state!==undefined) {
      state.values ??= {};
      state.values[kind]=value ?? null;
      this.kv.put(GENERATION+channel,state);
    }
    return {value,state,key};
  }
  private write(channel:string,kind:string,value:unknown,state=this.kv.get<Generations>(GENERATION+channel)):void {
    state ??= {rank:"",fresh:"",garbage:0,values:{}};
    state.values ??= {};
    state.values[kind]=value;
    this.kv.put(GENERATION+channel,state);
  }
  private value<T>(channel:string,kind:string):T|undefined {return this.read<T>(channel,kind).value;}
  private retire(channel:string,prefix:string,preserveFresh=false):void {
    this.kv.put<Garbage>(GARBAGE+crypto.randomUUID(),{prefix,cursor:"",channel,preserveFresh});
  }
  hasGarbage():boolean {return [...this.kv.list({prefix:GARBAGE,limit:1})].length>0;}
  drainGarbage():void {
    let left=Math.min(20,cleanupRemaining());
    if(left===0) return;
    for(const [jobKey,job] of [...this.kv.list<Garbage>({prefix:GARBAGE,limit:20})]) {
      if(left===0) break;
      const page=[...this.kv.list({prefix:job.prefix,startAfter:job.cursor,limit:left})];
      for(const [key] of page) {
        if(!spendCleanupRow()) return;
        left--;
        if(!job.preserveFresh || !key.startsWith(job.prefix+"fresh:")) this.kv.delete(key);
        job.cursor=key;
      }
      if(page.length===0) {
        if(!spendCleanupRow()) return;
        this.kv.delete(jobKey);left--;
        const state=this.kv.get<Generations>(GENERATION+job.channel);
        if(state!==undefined) {
          state.garbage--;
          if(state.garbage===0 && state.stopped) this.kv.delete(GENERATION+job.channel);
          else this.kv.put(GENERATION+job.channel,state);
        }
      } else this.kv.put(jobKey,job);
    }
  }
  start(channel:string,now:number):void {
    const key=this.marker(channel);
    if(this.kv.get(key)===undefined) {
      this.kv.put(key,now+1000);
      const state=this.kv.get<Generations>(GENERATION+channel);
      if(state?.stopped) this.kv.put(GENERATION+channel,{...state,stopped:false});
    }
  }
  active(channel:string):boolean {return this.kv.get(this.marker(channel))!==undefined;}
  channels():Array<{channel:string;due:number}> {
    return [...this.kv.list<number>({prefix:PREFIX+"due:"})].map(([key,due])=>({channel:key.slice(PREFIX.length+4),due})).sort((a,b)=>a.due-b.due);
  }
  due():number|null {return this.channels()[0]?.due ?? null;}
  defer(channel:string,due:number):void {this.kv.put(this.marker(channel),due);}
  rankDeadline(channel:string):number {return this.value<number>(channel,"rankDeadline") ?? 0;}
  markDeadline(channel:string,until:number):void {this.write(channel,"rankDeadline",until);}
  rankedUntil(channel:string):number {return this.value<number>(channel,"rankedUntil") ?? 0;}
  rankedThrough(channel:string):number {return this.value<number>(channel,"rankedThrough") ?? 0;}
  markThrough(channel:string,through:number):void {this.write(channel,"rankedThrough",through);}
  markRanked(channel:string,until:number,through:number):void {
    const state=this.kv.get<Generations>(GENERATION+channel) ?? {rank:"",fresh:"",garbage:0,values:{}};
    this.write(channel,"rankedUntil",until,state);this.write(channel,"rankedThrough",through,state);
  }
  invalidateRank(channel:string):void {this.write(channel,"rankedUntil",null);}
  has(channel:string,kind:string):boolean {return this.value(channel,kind)!==undefined;}
  pending(channel:string,kind:string):boolean {const queue=this.value<Queue>(channel,kind);return queue!==undefined && queue.head<queue.tail;}
  save<T>(channel:string,kind:string,ids:T[]):void {
    const state=this.kv.get<Generations>(GENERATION+channel),key=this.key(channel,kind,state);
    for(let i=0;i<ids.length;i+=PAGE) this.kv.put(`${key}:${i/PAGE}`,ids.slice(i,i+PAGE));
    this.write(channel,kind,{head:0,tail:ids.length},state);
  }
  append<T>(channel:string,kind:string,ids:T[]):void {
    const {value:queue,state,key}=this.read<Queue>(channel,kind);
    if(queue===undefined) return;
    for(const id of ids) {
      if(queue.tail-queue.head>=(channel==="" ? MAX_RETAINED_RECEIPTS+GATEWAY_RANK_RESERVE : MAX_CHANNEL_RETAINED_RECEIPTS+CHANNEL_RANK_RESERVE)) break;
      const pageKey=`${key}:${Math.floor(queue.tail/PAGE)}`,page=this.kv.get<T[]>(pageKey) ?? [];
      page[queue.tail++%PAGE]=id;this.kv.put(pageKey,page);
    }
    this.write(channel,kind,queue,state);
  }
  reset(channel:string,preserveFresh=false):void {
    const old=this.kv.get<Generations>(GENERATION+channel),rank=crypto.randomUUID();
    let garbage=(old?.garbage ?? 0)+1;
    this.retire(channel,this.namespace(channel,old?.rank),preserveFresh && (old===undefined || old.fresh===old.rank));
    if(!preserveFresh && old!==undefined && old.fresh!==old.rank) {this.retire(channel,this.namespace(channel,old.fresh)+(old.fresh==="" ? "fresh:" : ""));garbage++;}
    const values=preserveFresh ? Object.fromEntries(Object.entries(old?.values ?? {}).filter(([kind])=>kind.startsWith("fresh:"))) : {};
    this.kv.put<Generations>(GENERATION+channel,{rank,fresh:preserveFresh ? old?.fresh ?? "" : rank,garbage,values});
  }
  shift<T>(channel:string,kind:string):T|undefined {
    const {value:queue,state,key}=this.read<Queue>(channel,kind);
    if(queue===undefined || queue.head===queue.tail) return undefined;
    const pageKey=`${key}:${Math.floor(queue.head/PAGE)}`,id=this.kv.get<T[]>(pageKey)?.[queue.head%PAGE];
    if(id===undefined) throw new Error("retention_pressure_queue_invalid");
    queue.head++;
    if(queue.head%PAGE===0 || queue.head===queue.tail) this.kv.delete(pageKey);
    this.write(channel,kind,queue,state);return id;
  }
  unshift<T>(channel:string,kind:string,id:T):void {
    const {value:queue,state,key}=this.read<Queue>(channel,kind);
    if(queue===undefined || queue.head===0) throw new Error("retention_pressure_queue_invalid");
    queue.head--;
    const pageKey=`${key}:${Math.floor(queue.head/PAGE)}`,page=this.kv.get<T[]>(pageKey) ?? [];
    page[queue.head%PAGE]=id;this.kv.put(pageKey,page);this.write(channel,kind,queue,state);
  }
  stop(channel:string):void {
    this.reset(channel);
    this.kv.put(GENERATION+channel,{...this.kv.get<Generations>(GENERATION+channel)!,stopped:true});
    this.kv.delete(this.marker(channel));this.kv.delete(`retention-sleep:v1:${channel}`);this.kv.delete(`retention-refresh:v2:${channel}`);
  }
  clear():void {for(const {channel} of this.channels()) this.stop(channel);}
}

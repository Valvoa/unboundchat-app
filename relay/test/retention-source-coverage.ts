// SPDX-License-Identifier: MIT
import manifest from "./retention-sql-manifest.json";
import gatewaySource from "../src/gateway-relay.ts?raw";
import cleanupSource from "../src/retention-cleanup.ts?raw";

import type { Pin,SqlPin,Hole } from "../tool/retention-sql-manifest";
export type SourceStatement={site:string;parts:string[];form:string;owner:string;fragment?:true;holes?:Hole[]};
// Runtime replay consumes the reviewed subset without transporting TypeScript's
// compiler into workerd. The Node manifest test checks every current source.
export function sourceStatements(rows:readonly Pin[]=manifest as Pin[]):SourceStatement[] {
  return rows.filter((row):row is SqlPin=>row.kind==="statement" && row.registryReplay===true).map(row=>{
    const parts=row.sql!.split("${…}");
    const form="`"+parts.map((part,index)=>part+(row.holes?.[index] ? "${"+row.holes[index]!.text+"}" : "")).join("")+"`";
    return {site:row.paths[0]!.split("/").at(-1)!+":"+row.owner,parts,form,owner:row.owner,fragment:row.registryFragment,holes:row.holes};
  });
}
// Read literal chunks after concretizing table/scope holes for registry replay.
function literal(text:string,start:number):{end:number;parts:string[]} {
  const quote=text[start]!,parts:string[]=[];
  let chunk="",at=start+1;
  while(at<text.length) {
    const ch=text[at]!;
    if(ch==="\\") {chunk+=text[at+1] ?? "";at+=2;continue;}
    if(ch===quote) {parts.push(chunk);return {end:at+1,parts};}
    if(quote==='`' && text.slice(at,at+2)==="${") {
      parts.push(chunk);chunk="";at+=2;let depth=1;
      while(at<text.length && depth>0) {
        const next=text[at]!;
        if(['"',"'",'`'].includes(next)) at=literal(text,at).end;
        else {if(next==="{") depth++;if(next==="}") depth--;at++;}
      }
      continue;
    }
    chunk+=ch;at++;
  }
  throw new Error("source_sql_literal_unterminated");
}
export function matchesStatement(row:Pick<SourceStatement,"parts"|"fragment">,query:string):boolean {
  const compact=(value:string)=>value.match(/'(?:''|[^'])*'|"(?:""|[^"])*"|`[^`]*`|--[^\n]*(?:\n|$)|\/\*[\s\S]*?\*\/|[a-z_]\w*|\d+(?:\.\d+)?|>=|<=|<>|!=|\|\||[^\s]/gi)?.map(part=>/^(?:['"`]|--|\/\*)/.test(part)?part:part.toLowerCase()).join("\0") ?? "";
  const input=compact(query);
  // One reviewed correlated helper is replayed inside EXISTS, with both SQL
  // parentheses required. Standalone statements must match both boundaries.
  if(row.fragment) return row.parts.length===1 && input.includes(compact("("+row.parts[0]!+")"));
  let cursor=0;
  return row.parts.every((part,index)=>{
    const text=compact(part);
    const at=index===row.parts.length-1 && text ? input.length-text.length : input.indexOf(text,cursor);
    if(index===0 && text && at!==0 || at<cursor) return false;
    if(at<0 || input.slice(at,at+text.length)!==text) return false;
    cursor=at+text.length;return true;
  });
}
export function uncoveredStatements(statements:Iterable<string>,rows:readonly Pin[]=manifest as Pin[]):SourceStatement[] {
  const queries=[...statements];
  // Ordered literal chunks are a linear wildcard matcher. A regex with many
  // template holes can backtrack exponentially on a long correlated query.
  const forms=sourceStatements(rows);
  const expanded=forms.flatMap(row=>{
    if(!row.form.includes("${table}")) return [row];
    // Only resolved inventory expressions contribute table names. Whole-body
    // fallback dependencies contain other SQL and cannot define variants.
    const hole=row.holes?.find(hole=>hole.text==="table");
    if(hole?.dependencies.some(dep=>dep.name.includes(":mutation:"))) throw new Error("source_sql_mutable_table_inventory:"+row.site);
    const inventory=hole?.dependencies.filter(dep=>!dep.name.includes(":enclosing-function") &&
      /^(?:\[|[\w.]+$)/.test(dep.text.trim())).map(dep=>dep.text).join(" ") ?? "";
    let tables=[...new Set([...inventory.matchAll(/["']([a-z_]+)["']/g)].map(match=>match[1]!))];
    if(row.owner==="retentionExpiryPage") {
      const indexes=row.holes?.find(hole=>hole.text==="index")?.dependencies.find(dep=>dep.name==="indexes")?.text ?? "";
      tables=[...indexes.matchAll(/([a-z_]+)\s*:/g)].map(match=>match[1]!);
    }
    if(!tables.length) throw new Error("source_sql_table_inventory_missing:"+row.site);
    // Re-read the concrete table substitution in the template. Remaining
    // expressions keep their ordered-chunk matching, including scope variants.
    // These families always use the expiry helper; their local template
    // is constructed but never executed. Derive that from the current branch.
    const globalReceipt=/const globalReceipt = ([^;]+);/.exec(cleanupSource)?.[1] ?? "";
    const expiryOnly=[...globalReceipt.matchAll(/table === "([a-z_]+)"/g)].map(match=>match[1]!);
    const purgeSource=gatewaySource.split("  private purgeExpiredRowsMeasured(")[1]?.split("\n  private ")[0] ?? "";
    const delegated=[...purgeSource.matchAll(/if\s*\(table==="([^"]+)"\)\s*\{[\s\S]*?continue;\s*\}/g)].map(match=>match[1]!);
    return tables.filter(table=>!(row.owner==="purgeExpiredRowsMeasured" && delegated.includes(table)) && !(row.owner==="refreshPage" && row.form.includes("${seek}") && expiryOnly.includes(table))).map(table=>{
      const form=row.form.replaceAll("${table}",table),concrete=literal(form,0);
      return {...row,site:row.site+"["+table+"]",form,parts:concrete.parts};
    });
  });
  const scoped=expanded.flatMap(row=>{
    const scope=/\$\{(?:channel|channelId)\s*===?\s*(?:null|"")\s*\?\s*"([^"]*)"\s*:\s*"([^"]*)"\}/g;
    // A wildcard alone accepts either branch as evidence for both scopes.
    // Require each concrete global/channel shape independently.
    if(![...row.form.matchAll(scope)].length) return [row];
    return [0,1].map(branch=>{
      const form=row.form.replace(scope,(_match,global:string,channel:string)=>branch===0 ? global : channel);
      return {...row,site:row.site+"[scope="+(branch===0 ? "global" : "channel")+"]",form,parts:literal(form,0).parts};
    });
  });
  return scoped.filter(row=>!queries.some(query=>matchesStatement(row,query)));
}

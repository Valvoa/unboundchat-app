// SPDX-License-Identifier: MIT
/** Known limits: this is a conservative source inventory, not a JS interpreter.
 * Reflection/eval, SQL decoded or fetched at runtime, arbitrary builder methods,
 * and mutation through aliases/property setters are not statically reconstructed.
 * Such code needs an exact explicit allowlist entry with a reviewed reason
 * (unresolvedHoles for runtime inputs); pin its construction source, never silently
 * treat it as covered replay. Mutable array joins are rejected: use fixed arrays.
 * Not reconstructed (absent from relay/src on 15. 11. 2026., final review round):
 * branch conditions that select SQL fragments through imported constants
 * (if (flag) q += "..."), a SET clause supplied inside a resolved hole
 * (UPDATE t ${clause}), and UPDATE OR <conflict> ${table}. Code like that needs
 * the same explicit allowlist entry before it lands.
 */
/** Table-scoped SQL pins. Paths are evidence, never part of a pin's identity/hash. */
import ts from "typescript";
import { createHash } from "node:crypto";

export const retainedTables = ["app_events","event_recipients","push_dispatches","push_deliveries","messages","media_links","media_actions","user_submissions","outbound_requests","app_prompts","app_prompt_answers","app_control_actions","inbound_queue","relay_conversations","conversation_bucket_usage","conversation_dispatch_cursors","retained_usage","retained_totals","history_gap_counts","active_event_refs"];
// Derived from all 279 review8 forms, excluding CTEs (page), json_each and
// sqlite_master (guard introspection is explicitly scoped by function below).
export const legacyExtraTables = {
  channels: "legacy deletion and prompt ownership joins",
  conversation_scopes: "legacy conversation eligibility view",
  device_push_registrations: "legacy push registration/backfill queries",
  devices: "legacy device expiry, admission and acknowledgement queries",
  gateway_meta: "legacy admission epochs and gateway state",
  media_admission_epochs: "legacy media fencing/admission queries",
  media_object_writes: "legacy media write custody and reclamation queries",
  media_objects: "legacy media object expiry and fencing queries",
  push_provider_admission: "legacy push provider retry admission",
  push_terminal_failure_state: "legacy terminal push failure counters",
};
export const guardIntrospectionOwners = ["ensureRetentionGuards"];

// Exact owner/expression exceptions only. Runtime-selected table/column/branch
// values cannot be evaluated statically; their source and resolvable constants
// still participate in the statement hash. Additions require a reviewed reason.
export const unresolvedHoles: Record<string,string> = {
  "cleanupMetadataGuard:channel": "Runtime table selects NEW.channel_id or the global empty channel; selector initializer is pinned.",
  "cloudAuthenticatedExpiry:table": "Table is assigned by the authenticated identity.kind switch; runtime branch cannot be statically resolved.",
  "cloudAuthenticatedExpiry:predicate": "Predicate is assigned alongside table by the authenticated identity.kind switch.",
  "ensureRetentionGuards:trigger.name": "Trigger names come from the explicitly scoped sqlite_master catalog read; runtime schema is not statically resolvable.",
  "legacyOperationalRowsPresent:table": "Callback destructures the fixed gateway_meta/device_push_registrations inventory.",
  "legacyOperationalRowsPresent:prefix": "Callback destructures the fixed credential/token column-prefix inventory.",
  'releaseInactiveDispatch:channel===null ? "" : "channel_id=? AND "': "Optional channelId selects the global or channel-scoped dispatch branch.",
  "upgradePushFailureBound:trigger.name": "Trigger names come from the runtime sqlite_master catalog for push_terminal_failure_state.",
  "acceptAppSocket:nonceColumn": "Nonce column is chosen from the authenticated request shape.",
  "add:prefix": "Trigger OLD/NEW prefix is provided by install; helper source is pinned.",
  "add:covered(prefix)": "Trigger OLD/NEW prefix is provided by install; helper source is pinned.",
  "assert:ceiling": "Meter table/column inventory and quota ceiling are supplied by installMeter; helper source is pinned.",
  "assert:channel(name, columns, 'NEW.')": "Meter table/column inventory and quota ceiling are supplied by installMeter; helper source is pinned.",
  "backfillPushDeliveries:deviceId === undefined ? \"\" : \"AND d.device_id=?\"": "Optional device filter is selected from the request.",
  "catchUpEvents:channel===\"\" ? \"\" : \"channel_id=? AND \"": "Channel filter and eventEligibility fragments depend on runtime scope/time; fragment source is pinned.",
  "catchUpEvents:query": "Channel filter and eventEligibility fragments depend on runtime scope/time; fragment source is pinned.",
  "catchUpEvents:owed": "Channel filter and eventEligibility fragments depend on runtime scope/time; fragment source is pinned.",
  "catchUpEvents:activeOwed": "Channel filter and eventEligibility fragments depend on runtime scope/time; fragment source is pinned.",
  "catchUpEvents:guard": "Channel filter and eventEligibility fragments depend on runtime scope/time; fragment source is pinned.",
  "change:channel(name, columns, prefix)": "Meter table/column inventory, OLD/NEW prefix and +/- delta are supplied by installMeter; helper source is pinned.",
  "change:sign": "Meter table/column inventory, OLD/NEW prefix and +/- delta are supplied by installMeter; helper source is pinned.",
  "change:bytes(columns, prefix)": "Meter table/column inventory, OLD/NEW prefix and +/- delta are supplied by installMeter; helper source is pinned.",
  "change:sign * events": "Meter table/column inventory, OLD/NEW prefix and +/- delta are supplied by installMeter; helper source is pinned.",
  "change:sign * receipts": "Meter table/column inventory, OLD/NEW prefix and +/- delta are supplied by installMeter; helper source is pinned.",
  "change:active(prefix)": "Meter table/column inventory, OLD/NEW prefix and +/- delta are supplied by installMeter; helper source is pinned.",
  "change:activeBytes(prefix)": "Meter table/column inventory, OLD/NEW prefix and +/- delta are supplied by installMeter; helper source is pinned.",
  "change:sign * queued": "Meter table/column inventory, OLD/NEW prefix and +/- delta are supplied by installMeter; helper source is pinned.",
  "count:table===\"app_events\" ? \"events\" : \"queued\"": "RetainedHistory count accepts app_events/inbound_queue at runtime.",
  "count:table": "RetainedHistory count accepts app_events/inbound_queue at runtime.",
  "drainDeletedChannels:table": "Cleanup receipt table and optional channel filter come from the bounded deletion walk.",
  "drainDeletedChannels:table === \"user_submissions\" ? `AND NOT ${liveSubmissionMediaSql}` : \"\"": "Cleanup receipt table and optional channel filter come from the bounded deletion walk.",
  "drainDeletedChannels:channelId === undefined ? \"\" : \"WHERE channel_id=?\"": "Cleanup receipt table and optional channel filter come from the bounded deletion walk.",
  "drainSupersededPushes:channelId === undefined ? \"\" : \"WHERE channel_id=?\"": "Optional channel filter is selected by the cleanup caller.",
  "evictOne:channelId === \"\" ? \"\" : \"AND e.channel_id=?\"": "Runtime channel, background mode and eventEligibility parameters select guarded branches; helper source is pinned.",
  "evictOne:guard": "Runtime channel, background mode and eventEligibility parameters select guarded branches; helper source is pinned.",
  "evictOne:background ? `AND NOT EXISTS (${activeOwed})` : \"\"": "Runtime channel, background mode and eventEligibility parameters select guarded branches; helper source is pinned.",
  "evictOne:channelId === \"\" ? \"\" : \"WHERE channel_id=?\"": "Runtime channel, background mode and eventEligibility parameters select guarded branches; helper source is pinned.",
  "evictReceipt:channelId === \"\" ? \"\" : \"AND r.channel_id=?\"": "Runtime channel filter selects global or scoped receipt probe.",
  "forgetGaps:kind": "Column is the typed receipt identity kind supplied by the caller.",
  "installMeter:name": "Migration meter inventory supplies table names/columns; trigger helper source and constants are pinned.",
  "installMeter:quote(name)": "Migration meter inventory supplies table names/columns; trigger helper source and constants are pinned.",
  "installMeter:change(\"OLD.\", -1)": "Migration meter inventory supplies table names/columns; trigger helper source and constants are pinned.",
  "installMeter:change(\"NEW.\", 1)": "Migration meter inventory supplies table names/columns; trigger helper source and constants are pinned.",
  "installMeter:assert(MAX_RETAINED_BYTES - 64 * 1024)": "Migration meter inventory supplies table names/columns; trigger helper source and constants are pinned.",
  "installMeter:chargeChanged": "Migration meter inventory supplies table names/columns; trigger helper source and constants are pinned.",
  "installMeter:assert(MAX_RETAINED_BYTES)": "Migration meter inventory supplies table names/columns; trigger helper source and constants are pinned.",
  "nextPressureTransition:table": "Table comes from the fixed receipt/device deadline list.",
  "outstanding:table": "Table and WHERE predicate are supplied by the retention push accounting helper.",
  "outstanding:where": "Table and WHERE predicate are supplied by the retention push accounting helper.",
  "purgeExpiredRowsThrottled:table": "Table is selected by the fixed expiry-table walk.",
  'reconcileCloudHistory:CLOUD_AAD_TABLES.includes(table as typeof CLOUD_AAD_TABLES[number]) ? "aad_expires_at=COALESCE(aad_expires_at,expires_at)," : ""': "AAD preservation is selected by the pinned CLOUD_AAD_TABLES inventory and reconciliation plan.",
  "reconcileCloudHistory:table": "Table is selected by the cloud-history reconciliation plan; plan source is pinned.",
  "refreshPage:id": "Receipt table, column/order and scope come from the fixed ranking plan and saved runtime cursor; SQL fragment/helper source is pinned.",
  "refreshPage:expiryOrder ? \",expires_at\" : messageOrder ? \",message_id\" : \"\"": "Receipt table, column/order and scope come from the fixed ranking plan and saved runtime cursor; SQL fragment/helper source is pinned.",
  "refreshPage:table": "Receipt table, column/order and scope come from the fixed ranking plan and saved runtime cursor; SQL fragment/helper source is pinned.",
  "refreshPage:scopedPage ? \"WHERE channel_id=?\" : \"\"": "Receipt table, column/order and scope come from the fixed ranking plan and saved runtime cursor; SQL fragment/helper source is pinned.",
  "refreshPage:order.split(\",\").map(column=>column+\" DESC\").join(\",\")": "Receipt table, column/order and scope come from the fixed ranking plan and saved runtime cursor; SQL fragment/helper source is pinned.",
  "refreshPage:scopedPage ? \"channel_id=? AND \" : \"\"": "Receipt table, column/order and scope come from the fixed ranking plan and saved runtime cursor; SQL fragment/helper source is pinned.",
  "refreshPage:seek": "Receipt table, column/order and scope come from the fixed ranking plan and saved runtime cursor; SQL fragment/helper source is pinned.",
  "refreshPage:endSeek": "Receipt table, column/order and scope come from the fixed ranking plan and saved runtime cursor; SQL fragment/helper source is pinned.",
  "refreshPage:order": "Receipt table, column/order and scope come from the fixed ranking plan and saved runtime cursor; SQL fragment/helper source is pinned.",
  "refreshPage:alias": "Receipt table, column/order and scope come from the fixed ranking plan and saved runtime cursor; SQL fragment/helper source is pinned.",
  "refreshPage:event ? `e.sequence,CASE WHEN NOT EXISTS (${owed}) THEN 0 WHEN NOT EXISTS (${activeOwed}) THEN 1 ELSE 2 END AS rank` : `r.expires_at,r.${this.receiptIdentity(table)} AS identity`": "Receipt table, column/order and scope come from the fixed ranking plan and saved runtime cursor; SQL fragment/helper source is pinned.",
  "refreshPage:event ? guard : this.receiptGuard(table)": "Receipt table, column/order and scope come from the fixed ranking plan and saved runtime cursor; SQL fragment/helper source is pinned.",
  "refreshPage:globalReceipt && channelId!==\"\" ? \"AND r.channel_id=?\" : \"\"": "Receipt table, column/order and scope come from the fixed ranking plan and saved runtime cursor; SQL fragment/helper source is pinned.",
  "registerDevice:input.initialConversationThreads ? 1 : 0": "Conversation capability selects the constant 0/1 SQL branch.",
  "remove:prefix": "Trigger OLD/NEW prefix is provided by install; helper source is pinned.",
  "remove:covered(prefix)": "Trigger OLD/NEW prefix is provided by install; helper source is pinned.",
  "retentionExpiryPage:table": "Typed ExpiryTable selects a fixed table/index pair; index map source is pinned.",
  "retentionExpiryPage:index": "Typed ExpiryTable selects a fixed table/index pair; index map source is pinned."
};

export type Hole = { text:string; dependencies:{name:string;text:string}[]; unresolved:string[]; reason?:string };
export type SqlPin = {kind:"statement";owner:string;sql:string;hash:string;paths:string[];holes:Hole[];construction?:{text:string;dependencies:Hole["dependencies"];unresolved:string[]};registryReplay?:true;registryFragment?:true;noReplayNeeded?:string};
export type CallPin = {kind:"call-site-literal";owner:string;callee:string;argument:number;literal:string;hash:string;paths:string[]};
export type Pin = SqlPin | CallPin;
export const identity = (pin:Pin):string => JSON.stringify(pin.kind==="statement" ? [pin.kind,pin.owner,pin.sql] : [pin.kind,pin.owner,pin.callee,pin.argument]);
const hash = (value:unknown) => createHash("sha256").update(JSON.stringify(value)).digest("hex");
const compact = (text:string) => text.replace(/\s+/g," ").trim();
// Preserve quoted SQL values/identifiers and the newline ending a line comment.
export function normalizeSql(text:string):string {
  return text.match(/'(?:''|[^'])*'|"(?:""|[^"])*"|`[^`]*`|--[^\n]*(?:\n|$)|\s+|[^\s'"`-]+|-/g)?.map(part=>/^\s+$/.test(part)?" ":part).join("").trim() ?? "";
}
// Strip only SQL comments, preserving quoted values and identifiers verbatim.
function withoutComments(text:string):string {
  return text.replace(/'(?:''|[^'])*'|"(?:""|[^"])*"|`(?:``|[^`])*`|\[[^\]]*\]|--[^\n]*(?:\n|$)|\/\*[\s\S]*?\*\//g,
    token=>token.startsWith("--") || token.startsWith("/*") ? " " : token);
}
function name(node:ts.Node):string|undefined {
  const named=node as ts.NamedDeclaration;
  return named.name && (ts.isIdentifier(named.name) || ts.isStringLiteral(named.name)) ? named.name.text : undefined;
}
function owner(node:ts.Node):string {
  for(let p=node.parent;p;p=p.parent) {
    if(ts.isMethodDeclaration(p) || ts.isFunctionDeclaration(p) || ts.isGetAccessorDeclaration(p) || ts.isSetAccessorDeclaration(p)) return name(p) ?? "anonymous";
    if(ts.isVariableDeclaration(p) && p.initializer && (ts.isArrowFunction(p.initializer) || ts.isFunctionExpression(p.initializer))) return name(p) ?? "anonymous";
    if(ts.isConstructorDeclaration(p)) return "constructor";
  }
  // A named module binding remains stable when moved between modules.
  for(let p=node.parent;p;p=p.parent) if(ts.isVariableDeclaration(p)) return "module:"+(name(p) ?? p.name.getText());
  return "module";
}
function literal(node:ts.Node):node is ts.StringLiteral | ts.NoSubstitutionTemplateLiteral | ts.TemplateExpression {
  return ts.isStringLiteral(node) || ts.isNoSubstitutionTemplateLiteral(node) || ts.isTemplateExpression(node);
}
function pieces(node:ts.StringLiteral | ts.NoSubstitutionTemplateLiteral | ts.TemplateExpression):string[] {
  return ts.isTemplateExpression(node) ? [node.head.text,...node.templateSpans.map(span=>span.literal.text)] : [node.text];
}
export function scanSources(sources:Record<string,string>, strict=true):Pin[] {
  const files=new Map(Object.entries(sources).map(([path,text])=>[path,ts.createSourceFile(path,text,ts.ScriptTarget.Latest,true,ts.ScriptKind.TS)]));
  const pins=new Map<string,Pin>();
  const scopedTables=new Set([...retainedTables,...Object.keys(legacyExtraTables)]);
  const add=(pin:Pin)=>{
    const key=identity(pin),previous=pins.get(key);
    if(previous) {
      if(previous.hash!==pin.hash) throw new Error(`ambiguous SQL identity ${key}`);
      previous.paths=[...new Set([...previous.paths,...pin.paths])].sort();
    } else pins.set(key,pin);
  };
  // An in-memory compiler host resolves lexical shadows, import aliases and
  // re-exports without consulting disk, loading libraries or executing modules.
  const options:ts.CompilerOptions={noLib:true,target:ts.ScriptTarget.Latest,module:ts.ModuleKind.ESNext,moduleResolution:ts.ModuleResolutionKind.Bundler};
  const relativeModule=(from:string,to:string)=>{
    const base=from.split("/");base.pop();
    for(const part of to.split("/")) {if(part==="..") base.pop();else if(part!==".") base.push(part);}
    return base.join("/").replace(/\.ts$/,"")+".ts";
  };
  const host:ts.CompilerHost={
    getSourceFile:path=>files.get(path),getDefaultLibFileName:()=>"lib.d.ts",
    writeFile:()=>{throw new Error("read-only SQL scanner");},getCurrentDirectory:()=>"",
    getDirectories:()=>[],fileExists:path=>files.has(path),readFile:path=>sources[path],
    getCanonicalFileName:path=>path,useCaseSensitiveFileNames:()=>true,getNewLine:()=>"\n",
    resolveModuleNames:(names,from)=>names.map(module=>{
      const path=relativeModule(from,module);
      return module.startsWith(".") && files.has(path) ? {resolvedFileName:path,extension:ts.Extension.Ts} : undefined;
    }),
  };
  const checker=ts.createProgram([...files.keys()],options,host).getTypeChecker();
  const mutations=new Map<ts.Symbol,ts.Node[]>();
  const rootSymbol=(input:ts.Expression):ts.Symbol|undefined=>{
    let node=input;
    while(ts.isPropertyAccessExpression(node) || ts.isElementAccessExpression(node)) node=node.expression;
    return checker.getSymbolAtLocation(node);
  };
  const assignments=new Map<ts.Symbol,ts.BinaryExpression[]>();
  for(const file of files.values()) {
    const writes=(node:ts.Node)=>{
      if(ts.isBinaryExpression(node) && node.operatorToken.kind>=ts.SyntaxKind.FirstAssignment && node.operatorToken.kind<=ts.SyntaxKind.LastAssignment && ts.isIdentifier(node.left)) {
        const symbol=checker.getSymbolAtLocation(node.left);
        if(symbol) assignments.set(symbol,[...(assignments.get(symbol) ?? []),node]);
      }
      let mutated:ts.Expression|undefined;
      if(ts.isBinaryExpression(node) && node.operatorToken.kind>=ts.SyntaxKind.FirstAssignment && node.operatorToken.kind<=ts.SyntaxKind.LastAssignment &&
         (ts.isPropertyAccessExpression(node.left) || ts.isElementAccessExpression(node.left))) mutated=node.left;
      if(ts.isCallExpression(node) && ts.isPropertyAccessExpression(node.expression) &&
         ["push","pop","shift","unshift","splice","sort","reverse","fill","copyWithin"].includes(node.expression.name.text)) mutated=node.expression.expression;
      if(mutated) {
        const symbol=rootSymbol(mutated),decl=symbol?.valueDeclaration;
        if(symbol && decl && ts.isVariableDeclaration(decl) && decl.initializer && /^\s*\[/.test(decl.initializer.getText())) {
          mutations.set(symbol,[...(mutations.get(symbol) ?? []),node]);
        }
      }
      ts.forEachChild(node,writes);
    };writes(file);
  }
  // Cache only complete resolutions by root: runtime fallbacks depend on that
  // root's enclosing function, and traversal order determines duplicate names.
  // Identifier collection itself is context-free and reusable across roots.
  const resolutionCache=new Map<ts.Expression,Pick<Hole,"dependencies"|"unresolved">>();
  const referenceCache=new Map<ts.Node,ts.Identifier[]>();
  const resolve=(expression:ts.Expression):Pick<Hole,"dependencies"|"unresolved">=>{
    const cached=resolutionCache.get(expression);
    if(cached) return cached;
    const dependencies=new Map<string,string>(),unknown=new Set<string>(),seen=new Set<ts.Node>();
    const visit=(node:ts.Node)=>{
      if(seen.has(node)) return;seen.add(node);
      let refs=referenceCache.get(node);
      if(!refs) {
        refs=[];
        const collect=(n:ts.Node)=>{
          if(ts.isIdentifier(n) && !(ts.isPropertyAssignment(n.parent) && n.parent.name===n)) refs!.push(n);
          ts.forEachChild(n,collect);
        };collect(node);
        referenceCache.set(node,refs);
      }
      for(const id of refs) {
        let symbol=checker.getSymbolAtLocation(id);
        if(symbol && symbol.flags & ts.SymbolFlags.Alias) symbol=checker.getAliasedSymbol(symbol);
        const decl=symbol?.valueDeclaration;
        if(decl && decl.pos>=node.pos && decl.end<=node.end && decl.getSourceFile()===node.getSourceFile()) continue;
        let target:ts.Node|undefined;
        const variableValue=(binding:ts.VariableDeclaration):ts.Expression|undefined=>{
          if(binding.initializer) return binding.initializer;
          const loop=binding.parent.parent;
          return ts.isForOfStatement(loop) || ts.isForInStatement(loop) ? loop.expression : undefined;
        };
        if(decl && ts.isVariableDeclaration(decl)) {
          target=variableValue(decl);
          if(ts.isVariableDeclarationList(decl.parent) && !(decl.parent.flags & ts.NodeFlags.Const)) unknown.add(id.text);
        }
        else if(decl && ts.isBindingElement(decl)) {
          const binding=decl.parent.parent;
          if(ts.isVariableDeclaration(binding)) target=variableValue(binding);
        } else if(decl && ts.isPropertyDeclaration(decl)) target=decl.initializer;
        else if(decl && (ts.isMethodDeclaration(decl) || ts.isFunctionDeclaration(decl))) target=decl;
        // Destructured callback bindings still belong to the parameter, not
        // a variable initializer. Pin the collection that supplies each value.
        let parameter:ts.Node|undefined=decl;
        while(parameter && (ts.isBindingElement(parameter) || ts.isArrayBindingPattern(parameter) || ts.isObjectBindingPattern(parameter))) parameter=parameter.parent;
        let constructed=false;
        if(parameter && ts.isParameter(parameter)) {
          const callback=parameter.parent,call=callback.parent;
          if((ts.isArrowFunction(callback) || ts.isFunctionExpression(callback)) && ts.isCallExpression(call) &&
             ts.isPropertyAccessExpression(call.expression) && ["map","some","every","filter","forEach","flatMap","find","reduce"].includes(call.expression.name.text)) {
            const inventory=call.expression.expression;
            dependencies.set(`${id.text}:inventory`,inventory.getText().trim());
            visit(inventory);constructed=true;
          }
        }
        // A declaration without an initializer can be populated in a switch
        // (or reassigned later). Include every write to the same lexical symbol.
        if(decl && (ts.isVariableDeclaration(decl) || ts.isParameter(decl) || ts.isBindingElement(decl))) {
          for(const [index,assignment] of (symbol ? assignments.get(symbol) ?? [] : []).entries()) {
            dependencies.set(`${id.text}:assignment:${index}`,assignment.getText().trim());
            visit(assignment.right);constructed=true;
          }
        }
        // An inline conditional already spells out every concrete SQL branch;
        // its runtime selector's declaration is the remaining construction source.
        if(!target && !constructed && parameter && ts.isParameter(parameter)) {
          for(let branch:ts.Node|undefined=id;branch;branch=branch.parent) {
            if(ts.isConditionalExpression(branch)) {
              dependencies.set(`${id.text}:selector`,parameter.getText().trim());constructed=true;break;
            }
            if(branch===node) break;
          }
        }
        if(!target && !constructed && decl && (ts.isParameter(decl) || ts.isVariableDeclaration(decl) || ts.isBindingElement(decl) || ts.isPropertyDeclaration(decl))) {
          // Runtime inputs/catalog rows have no static construction inventory.
          // Conservatively pin the whole enclosing named function body.
          for(let enclosing=expression.parent;enclosing;enclosing=enclosing.parent) {
            if(ts.isMethodDeclaration(enclosing) || ts.isFunctionDeclaration(enclosing) ||
               (ts.isVariableDeclaration(enclosing) && enclosing.initializer && (ts.isArrowFunction(enclosing.initializer) || ts.isFunctionExpression(enclosing.initializer)))) {
              dependencies.set(`${id.text}:enclosing-function`,enclosing.getText().trim());break;
            }
          }
        }
        for(const [index,mutation] of (symbol ? mutations.get(symbol) ?? [] : []).entries()) {
          dependencies.set(`${id.text}:mutation:${index}`,mutation.getText().trim());
          visit(mutation);
        }
        if(target) {dependencies.set(id.text,target.getText().trim());visit(target);}
        else if(decl && (ts.isParameter(decl) || ts.isVariableDeclaration(decl) || ts.isBindingElement(decl) || ts.isPropertyDeclaration(decl))) unknown.add(id.text);
        else if(!symbol && !(ts.isPropertyAccessExpression(id.parent) && id.parent.name===id) && !["Number","Math","String","JSON","Date","Set","Object","Error","Proxy","Reflect","Symbol","WeakMap","undefined"].includes(id.text)) unknown.add(id.text);
      }
    };visit(expression);
    const result={dependencies:[...dependencies].map(([name,text])=>({name,text})).sort((a,b)=>a.name.localeCompare(b.name)),unresolved:[...unknown].sort()};
    resolutionCache.set(expression,result);
    return result;
  };
  // Assemble string expressions before classification: a keyword or table can
  // cross literal boundaries. Unknown operands remain hashed, resolved holes.
  type Construction={parts:string[];expressions:ts.Expression[]};
  const combine=(a:Construction,b:Construction):Construction=>({
    parts:[...a.parts.slice(0,-1),a.parts.at(-1)!+b.parts[0]!,...b.parts.slice(1)],
    expressions:[...a.expressions,...b.expressions],
  });
  const unwrap=(node:ts.Expression):ts.Expression=>{
    while(ts.isParenthesizedExpression(node) || ts.isAsExpression(node) || ts.isNonNullExpression(node)) node=node.expression;
    return node;
  };
  const initializer=(node:ts.Expression):ts.Expression|undefined=>{
    let symbol=checker.getSymbolAtLocation(node);
    if(symbol && symbol.flags & ts.SymbolFlags.Alias) symbol=checker.getAliasedSymbol(symbol);
    const decl=symbol?.valueDeclaration;
    return decl && ts.isVariableDeclaration(decl) && (decl.parent.flags & ts.NodeFlags.Const) && !assignments.has(symbol!) ? decl.initializer : undefined;
  };
  const mutableJoins=new Set<ts.Node>();
  // Connect literal seeds back to their lexical binding. A literal itself has
  // no identifier reference, so resolving it alone cannot see later writes.
  const bindingFor=(node:ts.Node):ts.Identifier|undefined=>{
    let parent=node.parent;
    while(parent && !ts.isStatement(parent)) {
      if(ts.isCallExpression(parent) && !(ts.isPropertyAccessExpression(parent.expression) && ["concat","join"].includes(parent.expression.name.text))) return undefined;
      if(ts.isObjectLiteralExpression(parent) || ts.isPropertyAssignment(parent)) return undefined;
      if(ts.isVariableDeclaration(parent) && ts.isIdentifier(parent.name)) return parent.name;
      if(ts.isBinaryExpression(parent) && assignments.get(checker.getSymbolAtLocation(parent.left)!)?.includes(parent) && ts.isIdentifier(parent.left)) return parent.left;
      parent=parent.parent;
    }
    return undefined;
  };
  const construct=(input:ts.Expression,seen=new Set<ts.Node>(),head=false):Construction=>{
    const node=unwrap(input);
    if(!seen.has(node)) {
      const next=new Set(seen).add(node);
      if(ts.isIdentifier(node)) {
        const symbol=checker.getSymbolAtLocation(node),decl=symbol?.valueDeclaration;
        const writes=symbol ? assignments.get(symbol) ?? [] : [];
        if(writes.length && decl && ts.isVariableDeclaration(decl)) {
          let result:Construction=decl.initializer ? construct(decl.initializer,next,true) : {parts:[""],expressions:[]};
          for(const write of writes) result=combine(result,construct(write.right,next,true));
          return result;
        }
      }
      if(head) {const value=initializer(node);if(value) return construct(value,next,true);}
      if(literal(node)) return {parts:pieces(node),expressions:ts.isTemplateExpression(node)?node.templateSpans.map(span=>span.expression):[]};
      if(ts.isBinaryExpression(node) && node.operatorToken.kind===ts.SyntaxKind.PlusToken) return combine(construct(node.left,next,true),construct(node.right,next));
      if(ts.isCallExpression(node) && ts.isPropertyAccessExpression(node.expression) && node.expression.name.text==="concat") {
        return node.arguments.reduce((result,arg)=>combine(result,construct(arg,next,true)),construct(node.expression.expression,next,true));
      }
      if(ts.isConditionalExpression(node)) return combine(construct(node.whenTrue,next,true),construct(node.whenFalse,next,true));
      if(ts.isCallExpression(node) && ts.isPropertyAccessExpression(node.expression) && node.expression.name.text==="join") {
        let array=unwrap(node.expression.expression);
        const symbol=rootSymbol(array);
        if(symbol && mutations.has(symbol)) mutableJoins.add(node);
        const value=initializer(array);
        if(value) array=unwrap(value);
        const separator=node.arguments[0];
        if(ts.isArrayLiteralExpression(array) && (!separator || ts.isStringLiteral(separator))) {
          const sep=separator?.text ?? ",";
          return array.elements.reduce<Construction>((result,element,index)=>combine(combine(result,{parts:[index?sep:""],expressions:[]}),construct(element,next)),{parts:[""],expressions:[]});
        }
      }
    }
    return {parts:["",""],expressions:[input]};
  };
  const candidates:{node:ts.Expression;path:string}[]=[];
  for(const [path,file] of files) {
    const visit=(node:ts.Node)=>{
      const composed=ts.isBinaryExpression(node) && node.operatorToken.kind===ts.SyntaxKind.PlusToken ||
        ts.isCallExpression(node) && ts.isPropertyAccessExpression(node.expression) && ["join","concat"].includes(node.expression.name.text);
      if(literal(node) || composed || ts.isVariableDeclaration(node) && ts.isIdentifier(node.name) && assignments.has(checker.getSymbolAtLocation(node.name)!)) candidates.push({node:(ts.isVariableDeclaration(node)?node.name:node) as ts.Expression,path});
      ts.forEachChild(node,visit);
    };visit(file);
  }
  for(const {node,path} of candidates) {
    const {parts,expressions}=construct(node);
    if(ts.isIdentifier(node) && !parts.some(part=>part.trim())) continue;
    // Prefix discovery does not need every hole's dependency closure. With no
    // literal prefix, the existing recognizer uses a dependency whose name is
    // exactly the first hole text. Only a bare identifier can match that key:
    // property accesses/numeric arithmetic cannot, regardless of their methods'
    // dependencies. Ambiguous identifier prefixes retain full resolution.
    const first=expressions[0];
    const prefix=withoutComments(parts[0]!).trim() || (first && ts.isIdentifier(first)
      ? resolve(first).dependencies.find(dep=>dep.name===first.getText())?.text.replace(/^[`'"]/,"") : "") || "";
    // Scan each statement boundary too (e.g. PRAGMA followed by retained DML).
    if(!/(?:^|;)\s*(?:EXPLAIN(?:\s+QUERY\s+PLAN)?\s+)?(?:SELECT|WITH|DELETE|UPDATE|INSERT|REPLACE|CREATE|ALTER|DROP)\b/i.test(prefix)) continue;
    const sql=normalizeSql(parts.join("${…}")),own=owner(node);
    if(/^UPDATE\b/i.test(sql) && !/\bSET\b/i.test(sql)) continue; // operation labels, not executable updates
    const binding=bindingFor(node),symbol=binding && checker.getSymbolAtLocation(binding);
    const mutableBinding=symbol && assignments.has(symbol) ? binding : undefined;
    const selfBinding=mutableBinding ?? (ts.isIdentifier(node) && assignments.has(checker.getSymbolAtLocation(node)!) ? node : undefined);
    const holes:Hole[]=expressions.map(expression=>{
      const resolved={...resolve(expression)};
      // Self references in q = q + tail / q = `${q}...` are cycles in
      // construction, not unknown runtime input. Every write is pinned below.
      if(selfBinding) resolved.unresolved=resolved.unresolved.filter(id=>id!==selfBinding.text);
      return {text:expression.getText(),...resolved};
    });
    const scopeText=withoutComments([...parts,...holes.flatMap(h=>h.dependencies.map(d=>d.text))].join(" "));
    const tables=[...scopeText.matchAll(/\b(?:FROM|JOIN|UPDATE(?:\s+OR\s+(?:ROLLBACK|ABORT|REPLACE|FAIL|IGNORE))?|INTO|TABLE(?:\s+IF\s+(?:NOT\s+)?EXISTS)?|ON)\s+(?:["`\[]?[a-z_][\w]*["`\]]?\s*\.\s*)?["`\[]?([a-z_][\w]*)/gi)].map(m=>m[1]!.toLowerCase());
    const dynamicTable=/\b(?:FROM|JOIN|UPDATE|INTO|TABLE(?:\s+IF\s+(?:NOT\s+)?EXISTS)?|ON)\s*\$\{/i.test(withoutComments(sql));
    if(!tables.some(t=>scopedTables.has(t) || t.startsWith("retention_")) && !dynamicTable && !(guardIntrospectionOwners.includes(own) && /sqlite_(?:master|schema)/i.test(scopeText))) continue;
    if(mutableJoins.has(node)) throw new Error(`mutable SQL array construction ${own}: use a fixed inventory before join`);
    for(const hole of holes) if(hole.unresolved.length) {
      hole.reason=unresolvedHoles[`${own}:${hole.text}`];
      if(hole.reason && hole.dependencies.some(dep=>dep.name.endsWith(":enclosing-function"))) {
        hole.reason+=" Untraceable runtime input: the whole enclosing function body is pinned as the conservative fallback.";
      }
      if(strict && !hole.reason) throw new Error(`unresolved SQL hole ${own}:${hole.text} (${hole.unresolved.join(",")})`);
    }
    let conditional:ts.ConditionalExpression|undefined;
    for(let parent:ts.Node|undefined=node.parent;parent && !ts.isStatement(parent);parent=parent.parent) {
      if(ts.isCallExpression(parent)) break;
      if(ts.isConditionalExpression(parent)) conditional=parent;
    }
    let construction=literal(node) && !mutableBinding ? undefined : {text:node.getText().trim(),...resolve(mutableBinding ?? node)};
    if(conditional) construction={text:conditional.getText().trim(),...resolve(conditional)};
    if(mutableBinding || ts.isIdentifier(node) && assignments.has(checker.getSymbolAtLocation(node)!)) {
      // Branch conditions and order of writes affect the built SQL as well.
      // Pin the lexical body conservatively, plus resolved external dependencies.
      let enclosing:ts.Node=node;
      while(enclosing.parent && !ts.isFunctionLike(enclosing) && !ts.isSourceFile(enclosing)) enclosing=enclosing.parent;
      construction={text:enclosing.getText().trim(),...resolve(mutableBinding ?? node)};
    }
    add({kind:"statement",owner:own,sql,hash:hash({sql,holes:holes.map(({text,dependencies})=>({text,dependencies})),...(construction?{construction}:{})}),paths:[path],holes,...(construction?{construction}:{})});
  }
  // A helper's bound SQL arguments can carry SQL-looking control literals.
  // Explicitly pin the legacy write_kind argument; unrelated calls stay out of scope.
  const callSites = new Set(["reclaimSettledMedia:insertMediaWrite:4"]); // write_kind is bound into media_object_writes; review8 pinned DELETE here.
  for(const [path,file] of files) {
    const visit=(node:ts.Node)=>{
      if(ts.isCallExpression(node)) {
        const callee=ts.isPropertyAccessExpression(node.expression) ? node.expression.name.text : ts.isIdentifier(node.expression) ? node.expression.text : undefined;
        if(callee) node.arguments.forEach((arg,index)=>{
          if(!callSites.has(`${owner(node)}:${callee}:${index}`)) return;
          if(ts.isStringLiteral(arg) || ts.isNoSubstitutionTemplateLiteral(arg) || ts.isNumericLiteral(arg) || arg.kind===ts.SyntaxKind.TrueKeyword || arg.kind===ts.SyntaxKind.FalseKeyword || arg.kind===ts.SyntaxKind.NullKeyword) {
            add({kind:"call-site-literal",owner:owner(node),callee,argument:index,literal:arg.getText(),hash:hash(arg.getText()),paths:[path]});
          }
        });
      }ts.forEachChild(node,visit);
    };visit(file);
  }
  return [...pins.values()].sort((a,b)=>identity(a).localeCompare(identity(b)));
}

// Every statement has an explicit replay disposition. Exceptions are exact
// identity entries with reviewed reasons in the manifest, never an owner glob.
// Regeneration transfers evidence only for an unchanged full construction hash.
// For a new/revised form, record registryReplay only after adding executed query
// evidence to the registry/replay fixture, or add an exact noReplayNeeded entry
// with its reviewed reason. Both dispositions are checked by the Node tests.
export function prepareManifest(current:Pin[],previous:Pin[]):Pin[] {
  const before=new Map(previous.map(pin=>[identity(pin),pin]));
  const missing:string[]=[];
  for(const pin of current) {
    if(pin.kind!=="statement") continue;
    const old=before.get(identity(pin));
    if(old?.kind==="statement" && old.hash===pin.hash && old.registryReplay) {pin.registryReplay=true;if(old.registryFragment) pin.registryFragment=true;}
    else if(old?.kind==="statement" && old.hash===pin.hash && old.noReplayNeeded?.trim()) pin.noReplayNeeded=old.noReplayNeeded;
    else missing.push(`statement ${pin.owner}: ${pin.sql} needs replay evidence (or an explicit reviewed noReplayNeeded reason)`);
  }
  // Also diagnose deletions/identity changes; --write must not erase the debt.
  const after=new Set(current.map(identity));
  for(const pin of previous) if(pin.kind==="statement" && (pin.registryReplay || pin.noReplayNeeded?.trim()) && !after.has(identity(pin))) {
    missing.push(`statement ${pin.owner}: ${pin.sql} lost replay evidence; review its replacement or removal`);
  }
  if(missing.length) throw new Error(missing.join("\n"));
  return current;
}

// Bun CLI; the Node test imports the scanner without filesystem side effects.
if((import.meta as ImportMeta & {main?:boolean}).main) {
  const {readFileSync,writeFileSync,readdirSync}=await import("node:fs");
  const sources:Record<string,string>={};
  for(const entry of readdirSync("src",{recursive:true,withFileTypes:true})) {
    if(entry.isFile() && entry.name.endsWith(".ts")) {const path=`${entry.parentPath}/${entry.name}`;sources[path]=readFileSync(path,"utf8");}
  }
  const current=scanSources(sources);
  const path="test/retention-sql-manifest.json";
  let previous:Pin[]=[];
  try {previous=JSON.parse(readFileSync(path,"utf8"));} catch(error) {if((error as {code?:string}).code!=="ENOENT") throw error;}
  prepareManifest(current,previous);
  const before=new Map(previous.map(pin=>[identity(pin),pin])),after=new Map(current.map(pin=>[identity(pin),pin]));
  const diff=[...new Set([...before.keys(),...after.keys()])].sort().flatMap(id=>{
    const a=before.get(id),b=after.get(id);
    return !a ? [`+ ${id}`] : !b ? [`- ${id}`] : a.hash!==b.hash ? [`~ ${id}`] : JSON.stringify(a)!==JSON.stringify(b) ? [`path/metadata ${id}`] : [];
  });
  console.log(diff.join("\n") || "retention SQL manifest is current");
  if(process.argv.includes("--write")) {writeFileSync(path,JSON.stringify(current,null,2)+"\n");console.log(`wrote ${current.length} retention SQL pins`);}
  else if(diff.length) process.exitCode=1;
}

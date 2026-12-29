// SPDX-License-Identifier: MIT
// V1 has no gap receipt. Save only the invisible prefix, so repeated polls can
// move past a large deleted/expired backlog without skipping a replayable row.
// A V2 client gets an explicit gap page instead.
type Position={after:number;through:number;generation:string};
export function legacyHistoryPage<Row extends Record<string,SqlStorageValue> & {sequence:number}>(
  sql:Pick<SqlStorage,"exec">,kv:SyncKvStorage,deviceId:string|undefined,generation:string,
  after:number,acknowledged:number,limit:number,now:number,scanBudget:number,
):Row[] {
  if(!Number.isInteger(scanBudget) || scanBudget<1 || scanBudget>6000) throw new Error("legacy_page_budget_invalid");
  const key="retention-legacy-page:v1:"+(deviceId ?? ""),saved=kv.get<Position>(key);
  let cursor=Math.max(after,acknowledged,saved?.after===after && saved.generation===generation ? saved.through : 0);
  let left=scanBudget;
  const found:Row[]=[];
  while(left>0 && found.length<limit) {
    const size=Math.min(left,Math.max(80,limit));
    const page=deviceId===undefined
      ? sql.exec<{sequence:number}>("SELECT sequence FROM app_events WHERE sequence>? ORDER BY sequence LIMIT ?",cursor,size).toArray()
      : sql.exec<{sequence:number}>(`SELECT event_sequence AS sequence FROM event_recipients
          WHERE device_id=? AND acknowledged=0 AND event_sequence>? ORDER BY event_sequence LIMIT ?`,deviceId,cursor,size).toArray();
    if(page.length===0) break;
    const rows=sql.exec<Row>(`WITH page AS MATERIALIZED (
        SELECT CAST(value AS INTEGER) AS sequence FROM json_each(?))
      SELECT e.* FROM page CROSS JOIN app_events e ON e.sequence=page.sequence
      WHERE e.expires_at>? AND EXISTS(SELECT 1 FROM relay_conversations c WHERE c.conversation_id=e.channel_id AND c.legacy_channel_id IS NOT NULL AND c.deleted_at IS NULL)
      ORDER BY e.sequence`,JSON.stringify(page.map(row=>row.sequence)),now).toArray();
    found.push(...rows.slice(0,limit-found.length));
    cursor=page.at(-1)!.sequence;
    left-=page.length;
    if(page.length<size) break;
  }
  const through=found[0]===undefined ? cursor : found[0].sequence-1;
  if(through>after && (saved?.after!==after || saved.through!==through || saved.generation!==generation)) kv.put<Position>(key,{after,through,generation});
  return found;
}

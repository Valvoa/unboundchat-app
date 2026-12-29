// SPDX-License-Identifier: MIT
/** SQLite's implicit rowid suffix is seekable after an exact expiry match.
 * A tuple `>(expiry,rowid)` can instead reread the entire equal-expiry prefix.
 * Two disjoint index ranges bound physical work, even when every timestamp is
 * identical. No eligibility predicate belongs inside either physical page. */
const indexes={
  outbound_requests:"outbound_requests_expiry",user_submissions:"user_submissions_expiry",
  app_prompt_answers:"app_prompt_answers_expiry",app_prompts:"app_prompts_record_expiry",
  app_control_actions:"app_control_actions_expiry",messages:"messages_expiry",
} as const;
export type ExpiryTable=keyof typeof indexes;
interface ExpiryRow extends Record<string,SqlStorageValue> {rowid:number;expires_at:number}
export function retentionExpiryPage(sql:Pick<SqlStorage,"exec">,table:ExpiryTable,
  expiry:number,rowid:number,limit:number,through=Number.MAX_SAFE_INTEGER):ExpiryRow[] {
  if(!Number.isInteger(limit) || limit<0 || limit>256) throw new Error("retention_expiry_page_invalid");
  if(limit===0 || expiry>through) return [];
  const index=indexes[table];
  const same=sql.exec<ExpiryRow>(`SELECT rowid,expires_at FROM ${table} INDEXED BY ${index}
    WHERE expires_at=? AND rowid>? ORDER BY rowid LIMIT ?`,expiry,rowid,limit).toArray();
  if(same.length===limit) return same;
  return [...same,...sql.exec<ExpiryRow>(`SELECT rowid,expires_at FROM ${table} INDEXED BY ${index}
    WHERE expires_at>? AND expires_at<=? ORDER BY expires_at,rowid LIMIT ?`,expiry,through,limit-same.length).toArray()];
}

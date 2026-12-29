# History import v1

Version: `history_import_v1`. P13 implementation proposal, 2026-10-22.
Independent review is required before release. No frozen rev-2 document,
cryptographic primitive, application operation, or vector changes.

## Authenticated extension

Use the existing encrypted `app_v3` application stream, current device membership,
registry scope, ordered delivery, durable inbox and delivery acknowledgements.
Explicitly requesting operation `history_import_v1` opts in. Unsupported peers
return `unsupported_operation`; never fall back to the old CLI `import` operation.
New apps advertise `history_import_v1` in the existing `protocol.accept` list;
the frozen protocol reply is unchanged. A direct valid extension request also
advertises support for that endpoint. The connector persists this per endpoint.
Before emitting any extension reply it requires every current trusted device to
have declared support; otherwise return the ordinary error operation with code
`history_peers_upgrade_required`. A protocol negotiation without the flag clears
that endpoint's support. Removed devices do not count. This prevents an older
trusted app being stranded by an unknown broadcast operation. Declared extension
support is a compatibility promise; an app downgrade cannot keep the same keys
while discarding its ability to read previously accepted extension envelopes.

Replies use `history_import_v1_result`, `scope:null`, `preview:null` and silent
notification class. Only connector-signed replies are accepted. Import does not
advance the ordinary conversation event cursor or submit an agent action.

Request bodies have EXACT fields:

```ts
{command:"list",after:string,limit:integer} // 1..20; initial after=""
{command:"begin",job:hex16,session:string}
{command:"page",job:hex16,cursor:{after:nonnegative,offset:nonnegative}}
{command:"cancel"|"resume",job:hex16}
```

Session IDs/cursors are opaque text (at most 200 characters, no control bytes).
A job is bound to its authenticated requesting endpoint and profile binding.
Begin retries must retain both IDs. Changed IDs or a different endpoint fail.
There are at most 10,000 retained jobs per binding; storage quotas still apply.
No request contains a database path, SQL, platform filter, tool grant or media URL.

## Discovery and source

Only the bound stock Hermes profile's `state.db` is read. Open with URI `mode=ro`
and `SQLITE_OPEN_READONLY`; never create, migrate, repair or checkpoint it. Verify
the stock schema, refuse unsupported schemas. Inventory is capped at 10,000
sessions, chains at 1,000 segments; over-cap inventories fail explicitly.
Read metadata in one SQLite snapshot. Roots and compression descendants become
one logical conversation; branch, delegate, reset and tool children never join
that chain. Distinct `/new` sessions stay distinct. Exclude lineages with a relay
session whose thread/chat ID is a known connector conversation. Do not enumerate
another binding's profile or invoke stock export/CLI as a fallback.

List returns `{command:"list",sessions:Session[],next:string|null}` in binary
session-ID order. `next` is the last returned ID when more exist. Session is:

```ts
{session:string,conversation:string,importedFrom:string,title:string|null,
 startedAt:milliseconds,endedAt:milliseconds|null,messageCount:nonnegative,
 readOnly:true}
```

`conversation = "hi-" + SHA256(UTF8(binding + NUL + rootSessionId))`.
Times are Unix milliseconds, titles have at most 255 characters. `messageCount`
is stock's summed segment count (includes carried rows); the actual imported
count can be lower. Deduplicate carried messages with stock `display_identity`,
or a digest of role/content/timestamp/tool calls for older null identities.
Compression summaries, model-only rows and withdrawn rows (`active=0,compacted=0`)
are excluded; compacted original parent history remains included.

## Historical event pages and receipts

Begin/cancel/resume return `{command,job,state,session,cursor}`. States are
`active`, `cancelled`, `complete`. Begin always returns the initial zero cursor,
so an app that lost the begin reply can retry from its own saved checkpoint.
Resume returns connector progress as information; the app MUST keep its own
committed cursor. Cancellation is durable. It retains committed data and blocks
pages (including saved page retries) until explicit resume. Complete is terminal.

Begin pins source file identity, segment IDs and a message ID high-water mark.
New rows are excluded; file replacement fails `history_source_changed`.
This is a bounded historical read, not a durable snapshot of concurrent edits:
Hermes edits during an import require a new job after the edit. Saved page retries
return identical data. No deleted row is reconstructed.

Page returns:

```ts
{command:"page",job,state,session,cursor:requested,next:Cursor,events:Historical[]}
Historical = {id:hex32,message:hex32,role:string,text:string,at:milliseconds,
              offset:nonnegative,final:boolean,unavailableMedia:nonnegative}
```

One page scans at most 32 rows (plus one lookahead), and carries at most 16
fragments, each at most 6,000 code points, packed into the 49,152-byte body cap. Message input is capped at 256 KiB; larger input
fails explicitly, never truncates. `offset` counts Unicode code points. An empty
page may still advance over duplicate rows. Completion requires no remaining
rows, never a claim inferred from a short network response. All replies fit
49,152 canonical body bytes, within existing envelope/mailbox caps.

`message = SHA256(UTF8(conversation + NUL + "uid:" + message_uid))` when
stock supplies a UID. UIDs survive stock cloning and edits. For older null-UID
rows, use the first encountered row ID and retain protected identity/row aliases
across jobs, so carried compression copies keep the original message identity.
Known identities with conflicting re-imported text fail rather than append a
second copy. Refreshing historical edits is outside this extension.
`id = SHA256(UTF8(message + NUL + decimalOffset))`. Display identity is lowercase
hex of the stock BLOB, or lowercase SHA256 of the compact JSON array
`[role,content,timestamp,tool_call_id,tool_calls,tool_name]` when absent. The app persists selected request intent before enqueue. Startup enqueues any
intent that had not yet reached the durable outbox, preserving its request/job
IDs, and drains completed orphan replies after projecting them. It saves
messages, fragment progress and page cursor atomically. Replayed fragments must match existing
text; they cannot append twice. The connector saves page, dedup receipts and
job progress in one existing encrypted-store transaction before replying.
Re-importing with another job retains conversation/message identities.

Roles and original times are retained. Tool calls are inert historical text,
never executable actions. Only stock's reserved NUL + `json:` prefix is decoded as structured content;
plain JSON text and double-encoded literal prefixes stay literal. Malformed
markers remain literal with a content-free observation. Structured text parts
are joined with newlines. Each
other multimodal part becomes an unavailable-media count; paths, URLs, file
contents and executable tool grants are not fetched or forwarded. Plain text is
retained exactly. Local metadata records `importedFrom`, `readOnly:true`, job,
state and committed cursor. Imported routes have no live relay root/thread.
All send, reply, media, rename, prompt and Stop paths must fail closed.

## Resume boundary

Stock `/resume` checks ownership for every adapter. A Telegram session fails
normal relay platform/chat/thread ownership. `--cross-room`/`--all` bypasses only
for an explicitly configured slash admin. Connector membership alone proves no
such role. P13 implements no continuation and no configuration changes.

## Privacy and qualification

Logs contain operation states and numeric counts only. Neither source IDs,
titles, roles, text, media paths, SQL errors nor DB paths enter operational logs.
App failures include a stable existing error code and error type only. The old
CLI importer is outside this extension and must not be selected by new callers.
Shared vectors: `protocol/vectors/history-import-v1.json`. UI and independent
review remain separate; no UI placement or English runtime strings are added.

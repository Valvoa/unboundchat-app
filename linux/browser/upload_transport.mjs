import { createHash } from 'node:crypto';
export const MAX_UPLOAD_BYTES = 8 * 1024 * 1024;
export function validUploadFile(file, withBytes = true) {
  return file && typeof file.id === 'string' && file.id.length > 0 && file.id.length <= 120 &&
    typeof file.name === 'string' && file.name.length > 0 && file.name.length <= 200 &&
    !/[\\/\x00-\x1f\x7f]/.test(file.name) && !['.','..'].includes(file.name) &&
    typeof file.mime === 'string' && /^[a-z0-9!#$&^_.+-]+\/[a-z0-9!#$&^_.+-]+$/.test(file.mime) &&
    Number.isInteger(file.size) && file.size >= 0 && file.size <= MAX_UPLOAD_BYTES &&
    /^[a-f0-9]{64}$/.test(file.digest) && (!withBytes || typeof file.bytes === 'string');
}
export function acceptsUpload(accept, file) {
  const choices = accept.split(',').map(value => value.trim().toLowerCase()).filter(Boolean);
  return choices.length === 0 || choices.some(value => value.startsWith('.') ?
    file.name.toLowerCase().endsWith(value) : value.endsWith('/*') ?
    file.mime.startsWith(value.slice(0, -1)) : value === file.mime);
}

// Runs in the isolated world on the exact resolved input. Reads no file bytes.
export const uploadFactsFunction = `function(){
  const el=this;
  if(!el.isConnected || el.ownerDocument!==document || el.localName!=='input' || el.type!=='file' || el.disabled || el.webkitdirectory)return null;
  if(location.protocol!=='http:' && location.protocol!=='https:')return null;
  const form=el.form;
  return {origin:location.origin,url:location.href,accept:el.accept,multiple:el.multiple,
    signature:JSON.stringify([el.id,el.name,el.type,el.accept,el.multiple,
      el.getAttribute('aria-label'),el.getAttribute('aria-labelledby'),
      Array.from(el.labels||[]).map(label=>label.textContent),
      form?.action,form?.method,form?.enctype]),
    files:Array.from(el.files||[]).map(file=>({name:file.name,size:file.size}))};
}`;

/** A single approved attempt. Any reply loss after assignment is UNKNOWN. */
export async function uploadFile({file, expected, inspect, assign, readback, isCurrent, settlement = () => null, deferredDispatch = false}) {
  const result = code => ({ok:code==='OK',code,assigned:code==='OK',unknown:code==='TIMEOUT'});
  let dispatched=false;
  if (!validUploadFile(file)) return result('INVALID');
  const bytes=Buffer.from(file.bytes,'base64');
  if(bytes.toString('base64')!==file.bytes || bytes.length!==file.size ||
      createHash('sha256').update(bytes).digest('hex')!==file.digest)return result('UPLOAD_CHANGED');
  try {
    if(!isCurrent())return result('UPLOAD_CHANGED');
    if(JSON.stringify(await inspect())!==JSON.stringify(expected) || !isCurrent())return result('UPLOAD_CHANGED');
    // Inspection is asynchronous; resolve again before giving the sink bytes.
    if(JSON.stringify(await inspect())!==JSON.stringify(expected) || !isCurrent())return result('UPLOAD_CHANGED');
    if(!deferredDispatch)dispatched=true;
    await assign(bytes,()=>{dispatched=true;});
    if(!isCurrent())return result('TIMEOUT');
    const files=await readback();
    if(!isCurrent())return result('TIMEOUT');
    return result(files?.length===1 && files[0].name===file.name && files[0].size===file.size ? 'OK' : 'TIMEOUT');
  } catch(error) {
    // Returned uncertainty/refusal is visible; there is no retry or fallback.
    return result(dispatched?'TIMEOUT':'UPLOAD_CHANGED');
  } finally {
    // A timed-out browser call may still be reading the buffer. Erase it only
    // after that exact call settles; nativeCdpPending blocks another effect.
    const pending=settlement();
    if(pending)void Promise.resolve(pending).then(()=>bytes.fill(0),()=>bytes.fill(0));
    else bytes.fill(0);
  }
}

/** Public payload API keeps the selected File alive after buffer retirement.
 * The pinned in-process adapter is used only to compare native node identity.
 * A selector match alone can never replace an approved backend node.
 */
export async function setPlaywrightUpload({page,frameId,backendNodeId,buffer,file,recheck,isCurrent,onDispatch}) {
  const frame=page.frames().find(frame=>frame._connection?.toImpl?.(frame)?._id===frameId);
  if(!frame)throw new Error('upload_frame_unavailable');
  const candidates=await frame.locator('input[type="file"]').elementHandles();
  if(candidates.length>64) {
    await Promise.all(candidates.map(handle=>handle.dispose()));
    throw new Error('upload_target_limit');
  }
  try {
    let exact;
    for(const handle of candidates) {
      const native=handle._connection?.toImpl?.(handle);
      const client=native?._context?.delegate?._client;
      if(!client || !native._objectId)throw new Error('upload_native_identity_unavailable');
      const described=await client.send('DOM.describeNode',{objectId:native._objectId,depth:0});
      if(described.node?.backendNodeId===backendNodeId)exact=handle;
    }
    if(!exact)throw new Error('upload_target_changed');
    {
      if(buffer.length!==file.size || createHash('sha256').update(buffer).digest('hex')!==file.digest ||
          !isCurrent() || !await recheck() || !isCurrent())throw new Error('upload_target_changed');
      // ElementHandle.setInputFiles has one _setInputFiles call, no locator retry.
      onDispatch();
      await exact.setInputFiles({name:file.name,mimeType:file.mime,buffer},{timeout:5000});
    }
  } finally {await Promise.all(candidates.map(handle=>handle.dispose()));}
}

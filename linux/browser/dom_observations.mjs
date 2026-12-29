// Reading ideas adapted from browser-use (MIT, Copyright (c) 2024 Gregor Zunic).
// See assets/agent_skills/NOTICE.md for the full notice and pinned source.

/** Optional CDP facts over identities supplied by the private page reader.
 * transport must bound every call, throw with code TIMEOUT on timeout, and
 * retain the exact page owner. It must not evaluate in the page's main world.
 * sanitizeObservationText is an async batch over the owning private reader.
 * Values stay private; no raw native labels leave this reader.
 * No returned hint mints a ref or grants action/approval authority.
 */
export async function readDomObservations({doc, refs, transport, isCurrent, sanitizeObservationText,
  sensitiveRefs = new Set(), scanListeners = false}) {
  if (!/^[a-f0-9]{32}$/.test(doc) || !(refs instanceof Map) ||
      [...refs].some(([id,ref]) => !Number.isSafeInteger(id) || id<=0 ||
        typeof ref !== 'string' || !/^(?:f[1-9][0-9]*)?e[1-9][0-9]*(?:_[A-Za-z0-9_-]{22})?$/.test(ref))) {
    throw new TypeError('Invalid CDP observation owner');
  }
  const ids = new Map([...refs].slice(0,3000)), facts = {}, features = {};
  let calls=0, limited=ids.size<refs.size;
  const started=Date.now();
  const clean = value => String(value ?? '').slice(0,2048);
  const fact = id => {
    const ref = ids.get(id);
    if (!ref || sensitiveRefs.has(ref)) return null;
    return facts[ref] ||= {};
  };
  async function request(feature,method,args) {
    if(Date.now()-started>=5000){features[feature]='timedOut';limited=true;return null;}
    if (!isCurrent() || ++calls>136) {features[feature]='unavailable';limited=true;return null;}
    try {
      const raw=await transport(method,args);
      if (!isCurrent()) return null;
      if (!raw || typeof raw!=='object' || Array.isArray(raw)) {features[feature]='unsupported';return null;}
      features[feature]='available';return raw;
    } catch(error) {
      // The status is visible, without leaking a CDP exception or page data.
      features[feature]=error?.code==='TIMEOUT'?'timedOut':'unsupported';return null;
    }
  }
  const ax=await request('ax','Accessibility.getFullAXTree',{});
  if (Array.isArray(ax?.nodes)) {
    limited ||= ax.nodes.length>3000;
    for (const node of ax.nodes.slice(0,3000)) {
      const target=node && !node.ignored && fact(node.backendDOMNodeId);
      if (!target) continue;
      for (const key of ['role','name','description']) if (typeof node[key]?.value==='string') target[key]=clean(node[key].value);
      for (const prop of (Array.isArray(node.properties)?node.properties:[]).slice(0,30)) {
        if (!['checked','selected','expanded','pressed','disabled','required','readonly',
          'invalid','focusable','editable','settable','keyshortcuts'].includes(prop?.name)) continue;
        target[prop.name]=typeof prop.value?.value==='boolean'?prop.value.value:clean(prop.value?.value);
      }
    }
  }
  const paint=await request('paint','DOMSnapshot.captureSnapshot',{
    computedStyles:[],includePaintOrder:true,includeDOMRects:true});
  if (Array.isArray(paint?.documents)) {
    limited ||= paint.documents.length>20;
    const frameOwners=new Map(), idsForOwner=ids;
    for (const document of paint.documents.slice(0,20)) {
      const ids=document?.nodes?.backendNodeId, children=document?.nodes?.contentDocumentIndex;
      if(!Array.isArray(ids)||!Array.isArray(children?.index)||!Array.isArray(children?.value))continue;
      for(let i=0;i<children.index.length&&i<children.value.length&&i<3000;i++) {
        const index=children.index[i], child=children.value[i];
        if(!Number.isSafeInteger(index)||index<0||index>=ids.length||
          !Number.isSafeInteger(child)||child<0||child>=20)continue;
        const ref=ids.length && idsForOwner.get(ids[index]);
        if(ref&&!sensitiveRefs.has(ref))frameOwners.set(child,ref);
      }
    }
    for (let documentIndex=0;documentIndex<paint.documents.length&&documentIndex<20;documentIndex++) {
      const document=paint.documents[documentIndex];
      const ids=document?.nodes?.backendNodeId, layout=document?.layout;
      if (!Array.isArray(ids) || !Array.isArray(layout?.nodeIndex)) continue;
      limited ||= layout.nodeIndex.length>3000;
      for (let i=0;i<layout.nodeIndex.length&&i<3000;i++) {
        const target=fact(ids[layout.nodeIndex[i]]);
        if (!target) continue;
        // Native bounds use document coordinates; no raw frame ids are exported.
        if(frameOwners.has(documentIndex))target.frameOwnerRef=frameOwners.get(documentIndex);
        const x=document.scrollOffsetX,y=document.scrollOffsetY;
        if(Number.isFinite(x)&&Number.isFinite(y)&&Math.abs(x)<=1e7&&Math.abs(y)<=1e7)target.documentScroll={x,y};
        const box=layout.bounds?.[i];
        if (Array.isArray(box)&&box.length===4&&box.every(n=>Number.isFinite(n)&&Math.abs(n)<=1e7)) target.bounds=box;
        if (Number.isSafeInteger(layout.paintOrders?.[i])) target.paintOrder=layout.paintOrders[i];
      }
    }
  }
  // Describe only observed candidates. Fetching an entire pierced document
  // first would make the response unbounded before our local limits apply.
  for (const [id,ref] of [...ids].slice(0,32)) {
    if (!isCurrent() || sensitiveRefs.has(ref)) continue;
    const described=await request('closedShadow','DOM.describeNode',{backendNodeId:id,depth:1,pierce:true});
    if (Array.isArray(described?.node?.shadowRoots) && described.node.shadowRoots.slice(0,20).some(root=>root?.shadowRootType==='closed'))fact(id).closedShadow=true;
  }
  limited ||= ids.size>32;
  if (scanListeners) {
    for (const [id,ref] of [...ids].slice(0,32)) {
      if (!isCurrent() || sensitiveRefs.has(ref)) continue;
      const resolved=await request('listeners','DOM.resolveNode',{
        backendNodeId:id,objectGroup:`unbound_observations_${doc}`});
      const objectId=resolved?.object?.objectId;if(typeof objectId!=='string')continue;
      try {
        const listeners=await request('listeners','DOMDebugger.getEventListeners',{objectId,depth:1,pierce:false});
        if (Array.isArray(listeners?.listeners)) fact(id).clickListener=listeners.listeners.slice(0,100)
          .some(item=>['click','mousedown','mouseup','pointerdown','pointerup'].includes(item?.type));
      } finally {await request('listenerCleanup','Runtime.releaseObject',{objectId});}
    }
    limited ||= ids.size>32;
  } else features.listeners='unavailable';
  const labels=[],slots=[];
  for(const target of Object.values(facts))for(const [key,value] of Object.entries(target)) {
    if(typeof value!=='string')continue;
    delete target[key];if(labels.length>=3000){limited=true;continue;}
    labels.push(value);slots.push([target,key]);
  }
  try {
    for(let start=0;start<labels.length;start+=64) {
      if(!isCurrent())break;
      if(Date.now()-started>=5000){const error=new Error('sanitizer budget');error.code='TIMEOUT';throw error;}
      const batch=labels.slice(start,start+64), sanitized=await sanitizeObservationText(batch);
      if(!isCurrent())break;
      if(!Array.isArray(sanitized)||sanitized.length!==batch.length||sanitized.some(text=>typeof text!=='string'||text.length>200))throw new TypeError('Invalid sanitized browser labels');
      sanitized.forEach((text,i)=>{const [target,key]=slots[start+i];target[key]=text;});
    }
    features.sanitizer='available';
  } catch(error) {
    for(const [target,key] of slots)delete target[key];
    limited=true;features.sanitizer=error?.code==='TIMEOUT'?'timedOut':'unsupported';
  }
  return {doc,status:isCurrent()?'ok':'stale',facts:isCurrent()?facts:{},features,limited};
}

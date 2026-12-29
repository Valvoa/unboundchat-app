// Input ideas adapted from browser-use (MIT, Copyright (c) 2024 Gregor Zunic).
// Full notice: assets/agent_skills/NOTICE.md.

/// Actions composed inside the page agent's private world and target model.
const browserPageActionSource = r'''
  function result(code, beforeRev, detail = null) {
    return {ok:code === 'OK', code, detail, beforeRev, afterRev:rev,
      url:location.href, navigated:false, changedRefs:[],input:'js'};
  }
  function deepActive() {
    let active=document.activeElement;
    for(let depth=0;active?.shadowRoot?.activeElement && depth<100;depth++)active=active.shadowRoot.activeElement;
    return active;
  }
  function editsField(input) {
    const key=String(input.key || '');
    return ['fill','type'].includes(input.action) || input.action==='press' &&
      (['Backspace','Delete','Space'].includes(key) || Array.from(key).length===1);
  }
  async function act(input = {}) {
    scanCache=null;
    const beforeRev = rev;
    if (actionsReadOnly) return result('NEEDS_USER',beforeRev,'browser_page_bridge_unavailable');
    if (input.doc !== doc || input.ref && !/^e[1-9]\d*(?:_[A-Za-z0-9_-]{22})?$/.test(input.ref)) return result('STALE_REF', beforeRev);
    const el = input.ref ? resolve(input.ref) :
      actionForActive(input.action) ? deepActive() :
      input.action === 'scroll' ? document.scrollingElement : null;
    if (!el || el.nodeType!==1) return result('STALE_REF', beforeRev);
    if(el.ownerDocument!==document)return result('FRAME_UNAVAILABLE',beforeRev);
    if (input.expect && (input.expect.role && roleOf(el) !== input.expect.role ||
      input.expect.name && nameOf(el) !== input.expect.name)) return result('STALE_REF', beforeRev);
    const action = input.action;
    let movement=null,dispatched=false,actionPoint=null,inputReported=false;
    // A private receipt means guarded input was delivered, not that its page
    // handlers caused a later navigation. Preparing/focusing a target is insufficient.
    const reportInput=()=>{
      if(!inputReported && nativeBoundary && typeof input.nativeDispatch==='function') {
        inputReported=true;input.nativeDispatch();
      }
    };
    const targetRefusal=code=>result(dispatched?'TIMEOUT':code,beforeRev);
    const identity=[roleOf(el),nameOf(el),sensitivity(el,nameOf(el))];
    const effectIdentity=effectSignature(effectOf(input),!!input.approvedSubmit);
    const validNativeTarget = () => {
      if (!el.isConnected || identity.some((value,index)=>value !== [roleOf(el),nameOf(el),sensitivity(el,nameOf(el))][index])) return false;
      if(actionPoint){const at=deepHit(document,actionPoint.x,actionPoint.y);if(!at || !(at===el || el.contains(at) || at.shadowRoot?.contains(el)))return false;}
      const effect = effectOf(input);
      if(effectIdentity!==effectSignature(effect,!!input.approvedSubmit))return false;
      // Every execution world refuses payloads that cannot be approval-bound.
      if ((action === 'click' || action === 'press' && input.key === 'Enter') && effect.code) return false;
      if (!nativeBoundary) return true;
      if (nativeStopped || input.nativeSequence <= cancelledThrough || !input.nativeFence || el.disabled || el.getAttribute('aria-disabled') === 'true' || !el.isConnected || el.ownerDocument !== document ||
          input.nativeActive && el !== deepActive() ||
          input.nativeScroll && el !== document.scrollingElement) return false;
      const old = nativeNodes.get(el), expected = input.nativeFence.node;
      if (!old || !expected || old.role !== (roleOf(el) || 'generic') || old.name !== nameOf(el) ||
          old.sensitive !== sensitivity(el,nameOf(el)) ||
          expected.role !== old.role || expected.name !== old.name ||
          (expected.sensitive || null) !== old.sensitive) return false;
      // Input, selection and movement do not borrow a form-submit approval.
      if (!(action === 'click' || action === 'press' && input.key === 'Enter')) return true;
      const saved = nativeEffects.get(el);
      if (effect.code) return false;
      if (action === 'click' && saved?.click !== effectSignature(effect,false) ||
          action === 'press' && input.key === 'Enter' && saved?.enter !== effectSignature(effect,false)) return false;
      if (input.nativeFence.effect && effectSignature(effect) !== effectSignature(input.nativeFence.effect)) return false;
      if (effect.effect === 'transmit' && effect.method === 'post' && !input.approvedSubmit) return false;
      return true;
    };
    if(action==='type' && (typeof input.text!=='string' || input.text.length>1000 || /[\r\t]/.test(input.text) || el.localName!=='textarea' && !el.isContentEditable && input.text.includes('\n')))return result('INVALID',beforeRev);
    if (!validNativeTarget()) return targetRefusal('STALE_REF');
    if(el.localName==='input' && el.type==='file')return result('NEEDS_USER',beforeRev,'upload_requires_takeover');
    if (el.disabled || el.getAttribute('aria-disabled') === 'true') return result('DISABLED', beforeRev);
    if(action==='check' && (!/^(checkbox|radio)$/.test((el.control || el).type) || typeof input.checked!=='boolean' || (el.control || el).type==='radio' && !input.checked))return result('INVALID',beforeRev);
    if (['fill','type'].includes(action) && el.readOnly) return result('DISABLED',beforeRev);
    if (editsField(input) && sensitivity(el,nameOf(el)) && sensitivity(el,nameOf(el))!=='personal') {
      return result('NEEDS_USER', beforeRev, sensitivity(el,nameOf(el)));
    }
    try {
      if(['fill','type','select','press'].includes(action)) {
        if(viewOf(el)==='hidden')return result('NOT_VISIBLE',beforeRev);
        el.scrollIntoView({block:'center',inline:'center'});
        await new Promise(resolve=>requestAnimationFrame(resolve));scanCache=null;
        if(!validNativeTarget())return targetRefusal('STALE_REF');
        const clear=hitOf(el);
        if(clear.hit!=='clear')return result(clear.hit==='covered'?'COVERED':'NOT_VISIBLE',beforeRev,clear);
        actionPoint=clear.point;
      }
      if (action === 'click' || action === 'check' || action === 'hover' || action === 'scrollIntoView') {
        if (viewOf(el) === 'hidden') return result('NOT_VISIBLE', beforeRev);
        const scrollOwners=[];for(let owner=el;owner;owner=parentOf(owner))if(scrollOf(owner))scrollOwners.push([owner,owner.scrollLeft,owner.scrollTop]);
        const beforePage=[scrollX,scrollY];
        el.scrollIntoView({block:'center',inline:'center'});
        await new Promise(resolve => requestAnimationFrame(resolve));
        scanCache=null;
        if (!validNativeTarget()) return targetRefusal('STALE_REF');
        const hit = hitOf(el);
        if (hit.hit === 'covered') return result('COVERED', beforeRev, hit);
        if (action === 'scrollIntoView') return {...result('OK', beforeRev),movement:{moved:beforePage[0]!==scrollX || beforePage[1]!==scrollY || scrollOwners.some(([owner,x,y])=>owner.scrollLeft!==x || owner.scrollTop!==y),position:scrollOf(scrollOwners[0]?.[0]) || scrollOf(el.ownerDocument.scrollingElement)}};
        const x = hit.point?.x, y = hit.point?.y;
        if (hit.hit !== 'clear') return result('NOT_VISIBLE',beforeRev);
        actionPoint=hit.point;dispatched=true;
        if (action === 'hover') {
          el.dispatchEvent(new PointerEvent('pointerover',{bubbles:true,clientX:x,clientY:y}));
          el.dispatchEvent(new PointerEvent('pointerenter',{bubbles:false,composed:true,clientX:x,clientY:y,pointerType:'mouse'}));
          el.dispatchEvent(new MouseEvent('mouseover',{bubbles:true,composed:true,clientX:x,clientY:y}));
          el.dispatchEvent(new MouseEvent('mouseenter',{bubbles:false,composed:true,clientX:x,clientY:y}));
        } else if (action !== 'check' || !!(el.control || el).checked !== !!input.checked) {
          const pointer=(kind,bubbles=true)=>el.dispatchEvent(new PointerEvent(kind,{bubbles,cancelable:true,composed:true,clientX:x,clientY:y,pointerId:1,pointerType:'mouse',isPrimary:true,button:0,buttons:kind==='pointerdown'?1:0}));
          const mouse=kind=>el.dispatchEvent(new MouseEvent(kind,{bubbles:true,cancelable:true,composed:true,clientX:x,clientY:y,button:0,buttons:kind==='mousedown'?1:0}));
          pointer('pointerover');pointer('pointerenter',false);mouse('mouseover');
          el.dispatchEvent(new MouseEvent('mouseenter',{bubbles:false,composed:true,clientX:x,clientY:y}));
          if (!validNativeTarget()) return targetRefusal('STALE_REF');
          const down=pointer('pointerdown');
          const focus=down && mouse('mousedown');
          if (focus) el.focus?.();
          if (!validNativeTarget()) return targetRefusal('STALE_REF');
          pointer('pointerup');if(down)mouse('mouseup');
          scanCache=null;
          if (!validNativeTarget()) return targetRefusal('STALE_REF');
          if (hitOf(el).hit !== 'clear') return targetRefusal('COVERED');
          el.dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true,composed:true,clientX:x,clientY:y,button:0,detail:1}));
          if(action==='click')reportInput();
        }
        if (action === 'check' && !!(el.control || el).checked !== !!input.checked) return result('INVALID', beforeRev,'check_not_applied');
      } else if (action === 'fill' || action === 'type') {
        if (viewOf(el) === 'hidden') return result('NOT_VISIBLE', beforeRev);
        if (!validNativeTarget()) return targetRefusal('STALE_REF');
        const value = String(input.text ?? '');
        if (value.length > 32768 || action === 'type' && value.length > 1000) return result('INVALID', beforeRev);
        dispatched=true;el.focus();
        if (!validNativeTarget()) return targetRefusal('STALE_REF');
        const beforeInput=(data,inputType)=>el.dispatchEvent(new InputEvent('beforeinput',{bubbles:true,cancelable:true,composed:true,data,inputType}));
        let expected;
        if (el.isContentEditable) {
          const previous=el.textContent || '';
          const replacing=action==='fill' || input.clear;
          if (!beforeInput(value,replacing ? 'insertReplacementText' : 'insertText')) return result('INVALID',beforeRev,'input_cancelled');
          if (!validNativeTarget()) return targetRefusal('STALE_REF');
          const selection=el.ownerDocument.defaultView.getSelection?.();
          if(selection && el.ownerDocument.createRange) {
            const range=el.ownerDocument.createRange();range.selectNodeContents(el);
            if(!replacing)range.collapse(false);
            selection.removeAllRanges();selection.addRange(range);
            range.deleteContents();range.insertNode(el.ownerDocument.createTextNode(value));
            selection.collapseToEnd();
          } else el.textContent=replacing ? value : previous+value;
          expected=replacing ? value : previous+value;
          el.dispatchEvent(new InputEvent('input',{bubbles:true,composed:true,data:value,inputType:'insertText'}));
        } else if (el.localName === 'input' || el.localName === 'textarea') {
          const oldValue=el.value;
          const proto=el.localName==='textarea' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
          const setter=Object.getOwnPropertyDescriptor(proto,'value')?.set;
          if(!setter)return result('INVALID',beforeRev);
          const special=/^(date|time|datetime-local|month|week|range|color|number)$/.test(el.type);
          if(special) {
            // Validate on a detached native control. No partial date reaches the page.
            const probe=el.ownerDocument.createElement?.('input');
            if(!probe)return result('NEEDS_NATIVE',beforeRev);
            probe.type=el.type;
            for(const key of ['min','max','step'])if(el.getAttribute(key)!==null)probe.setAttribute(key,el.getAttribute(key));
            setter.call(probe,value);
            if(probe.value!==value || !probe.checkValidity())return result('INVALID',beforeRev,'invalid_native_value');
          }
          const replacing=action==='fill' || input.clear || special;
          if(replacing) {
            if(!beforeInput(value,'insertReplacementText'))return result('INVALID',beforeRev,'input_cancelled');
            if(!validNativeTarget())return targetRefusal('STALE_REF');
            setter.call(el,value);expected=value;
            if(typeof el.selectionStart==='number')el.setSelectionRange?.(value.length,value.length);
            el.dispatchEvent(new InputEvent('input',{bubbles:true,composed:true,data:value,inputType:'insertReplacementText'}));
          } else {
            let start=el.selectionStart ?? oldValue.length,end=el.selectionEnd ?? start;
            expected=oldValue.slice(0,start)+value+oldValue.slice(end);
            for(const char of value) {
              const init={bubbles:true,cancelable:true,composed:true,key:char};
              const down=el.dispatchEvent(new KeyboardEvent('keydown',init));
              const press=down && el.dispatchEvent(new KeyboardEvent('keypress',init));
              if(!press || !beforeInput(char,'insertText')) {
                el.dispatchEvent(new KeyboardEvent('keyup',init));
                return result('INVALID',beforeRev,'input_cancelled');
              }
              if(!validNativeTarget())return targetRefusal('STALE_REF');
              setter.call(el,el.value.slice(0,start)+char+el.value.slice(end));
              start+=char.length;end=start;
              if(typeof el.selectionStart==='number')el.setSelectionRange?.(start,start);
              el.dispatchEvent(new InputEvent('input',{bubbles:true,composed:true,data:char,inputType:'insertText'}));
              el.dispatchEvent(new KeyboardEvent('keyup',init));
            }
          }
        } else return result('INVALID',beforeRev);
        el.dispatchEvent(new Event('change',{bubbles:true}));
        reportInput();
        if(input.blur)el.blur();
        await new Promise(resolve=>requestAnimationFrame(resolve));
        if((el.isContentEditable ? el.textContent : el.value)!==expected)return result('INVALID',beforeRev,'value_reverted');
      } else if (action === 'select') {
        if (el.localName !== 'select') return result('NEEDS_NATIVE',beforeRev,'click the listbox, then choose an option');
        const values=input.values || input.labels || [];
        if(!Array.isArray(values) || values.length>50 || new Set(values).size!==values.length ||
            !el.multiple && values.length!==1)return result('INVALID',beforeRev);
        const options=Array.from(el.options),chosen=[];
        for(const value of values) {
          const matches=options.filter(option=>input.labels ? clean(option.label)===value : option.value===value || clean(option.label)===value);
          if(matches.length!==1 || matches[0].disabled || matches[0].parentElement?.disabled)return result('INVALID',beforeRev,'option_not_found');
          chosen.push(matches[0]);
        }
        if(!validNativeTarget())return targetRefusal('STALE_REF');
        dispatched=true;
        for(const option of options)option.selected=chosen.includes(option);
        el.dispatchEvent(new Event('input',{bubbles:true}));
        el.dispatchEvent(new Event('change',{bubbles:true}));
        await new Promise(resolve=>requestAnimationFrame(resolve));
        if(options.some(option=>option.selected!==chosen.includes(option)))return result('INVALID',beforeRev,'selection_reverted');
      } else if (action === 'press') {
        const key=String(input.key || '');
        if(key.includes('+'))return result('NEEDS_NATIVE',beforeRev,'native_key_required');
        if(!/^(Enter|Tab|Escape|ArrowDown|ArrowUp|ArrowLeft|ArrowRight|Backspace|Delete|PageDown|PageUp|Home|End|Space)$/.test(key))return result('INVALID',beforeRev);
        dispatched=true;el.focus?.();
        if(!validNativeTarget())return targetRefusal('STALE_REF');
        const init={bubbles:true,cancelable:true,composed:true,key};
        const accepted=el.dispatchEvent(new KeyboardEvent('keydown',init));
        if(key==='Enter')reportInput();
        if(accepted) {
          if(key==='Enter') {
            const form=el.form || el.closest?.('form');
            if(!validNativeTarget())return targetRefusal('STALE_REF');
            if(form)form.requestSubmit(/^(submit|image)$/.test(el.type) ? el : undefined);else el.click?.();
          } else if(key==='Tab') {
            collectSecrets();
            const nodes=walk(document.body,true,false).nodes.map(node=>resolve(node.ref))
              .filter(node=>node && !node.disabled && viewOf(node)==='visible' && node.tabIndex>=0)
              .sort((a,b)=>(a.tabIndex>0?a.tabIndex:Infinity)-(b.tabIndex>0?b.tabIndex:Infinity));
            const next=nodes[nodes.indexOf(el)+1];if(next)next.focus();else el.blur?.();
          } else if(['ArrowLeft','ArrowRight','Home','End','Backspace','Delete'].includes(key) &&
              /^(input|textarea)$/.test(el.localName) && !el.readOnly && typeof el.selectionStart==='number') {
            let start=el.selectionStart,end=el.selectionEnd;
            if(key==='ArrowLeft')start=end=Math.max(0,start-1);
            else if(key==='ArrowRight')start=end=Math.min(el.value.length,end+1);
            else if(key==='Home')start=end=0;
            else if(key==='End')start=end=el.value.length;
            else {
              if(start===end) {if(key==='Backspace')start=Math.max(0,start-1);else end=Math.min(el.value.length,end+1);}
              if(el.dispatchEvent(new InputEvent('beforeinput',{bubbles:true,cancelable:true,data:null,inputType:key==='Backspace'?'deleteContentBackward':'deleteContentForward'}))) {
                if(!validNativeTarget())return targetRefusal('STALE_REF');
                const proto=el.localName==='textarea'?HTMLTextAreaElement.prototype:HTMLInputElement.prototype;
                Object.getOwnPropertyDescriptor(proto,'value').set.call(el,el.value.slice(0,start)+el.value.slice(end));
                end=start;el.dispatchEvent(new InputEvent('input',{bubbles:true,inputType:'deleteContentBackward'}));
              }
            }
            el.setSelectionRange(start,end);
          } else if(key==='Space' && /^(checkbox|radio)$/.test(el.type))el.click();
          // Arrow/page handlers own their synthetic behavior; always pair keyup.

        }
        (key==='Tab' ? deepActive() || el : el).dispatchEvent(new KeyboardEvent('keyup',init));
        reportInput();
      } else if (action === 'scroll') {
        if(input.mode==='container' && (!input.ref || !scrollOf(el)) || input.mode==='element' && !input.ref)return result('INVALID',beforeRev,'scroll_target_required');
        let target=input.page || input.mode==='page' ? document.scrollingElement : el;
        if(!['page','container','element','text',undefined].includes(input.mode))return result('INVALID',beforeRev);
        if(input.mode==='text') {
          if(typeof input.text!=='string' || !input.text || input.text.length>1000)return result('INVALID',beforeRev);
          const found=readSnapshot({scope_ref:input.ref});
          const match=found.nodes?.find(node=>!node.sensitive && node.view!=='hidden' && node.hit!=='covered' && textForNode(node).includes(input.text));
          target=match ? resolve(match.ref) : null;
          if(target?.nodeType===3)target=target.parentElement;
          if(!target)return result('INVALID',beforeRev,'text_not_found');
        }
        const watched=[];let owner=target;
        for(let depth=0;owner && depth<100;owner=parentOf(owner),depth++)
          if(scrollOf(owner))watched.push([owner,owner.scrollLeft || 0,owner.scrollTop || 0]);
        const page=target.ownerDocument.scrollingElement;
        if(!watched.some(([el])=>el===page))watched.push([page,page.scrollLeft || 0,page.scrollTop || 0]);
        dispatched=true;
        if(input.mode==='element' || input.mode==='text')target.scrollIntoView({block:'center',inline:'nearest',behavior:'instant'});
        else {
          if(!/^(up|down|left|right)$/.test(input.direction))return result('INVALID',beforeRev);
          const amount=Math.max(1,Math.min(5000,Number(input.amount) || 600));
          const sign=/^(up|left)$/.test(input.direction)?-1:1;
          target.scrollBy({left:/^(left|right)$/.test(input.direction)?sign*amount:0,
            top:/^(up|down)$/.test(input.direction)?sign*amount:0,behavior:'instant'});
        }
        await new Promise(resolve=>requestAnimationFrame(resolve));scanCache=null;
        movement={moved:watched.some(([el,x,y])=>(el.scrollLeft || 0)!==x || (el.scrollTop || 0)!==y),
          position:scrollOf(target) || scrollOf(page)};
      } else return result('INVALID',beforeRev);
      mutationTime = performance.now();
      if (!await settle() || nativeBoundary && input.nativeSequence <= cancelledThrough) return result('TIMEOUT',beforeRev);
      const newer = snapshot({max_chars:2000,interactive_only:true,since:beforeRev,actionChanges:true});
      return {ok:true,code:'OK',detail:null,beforeRev,afterRev:newer.rev,url:location.href,
        navigated:false,changedRefs:newer.changedRefs || [],input:'js',...(movement?{movement}:{})};
    } catch (error) { return result(dispatched?'TIMEOUT':'INVALID',beforeRev,'action_exception'); }
  }
  function actionForActive(action) { return action === 'press'; }
  // Input ideas adapted from browser-use; MIT notice: assets/agent_skills/NOTICE.md
  // Copyright (c) 2024 Gregor Zunic. Tickets live only in the isolated world.
  const inputTickets=new Map();let ticketSequence=0;
  function inputValue(el) {
    if(!el.isContentEditable)return el.value || '';
    // Native editing creates block rows and a trailing caret placeholder BR.
    // Read logical line breaks, not layout wrapping or concatenated textContent.
    const read=node=>{
      if(node.nodeType===3)return node.data;
      let text='';
      Array.from(node.childNodes).forEach((child,index)=>{
        if(child.nodeType===1 && child.localName==='br') {
          if(index<node.childNodes.length-1)text+='\n';
        } else {
          if(index>0 && child.nodeType===1 && /^(div|p|li|h[1-6])$/.test(child.localName))text+='\n';
          text+=read(child);
        }
      });
      return text;
    };
    return read(el);
  }
  async function prepareInput(input) {
    scanCache=null;
    const beforeRev=rev;
    if(actionsReadOnly || nativeStopped)return result('NEEDS_USER',beforeRev);
    if(input.doc!==doc)return result('STALE_REF',beforeRev);
    const el=input.ref ? resolve(input.ref) : input.action==='press' ? deepActive() : null;
    if(!el || el.nodeType!==1 || !el.isConnected)return result('STALE_REF',beforeRev);
    // A CDP owner acts in exactly one frame. WebViews must not borrow child refs.
    if(el.ownerDocument!==document)return result('FRAME_UNAVAILABLE',beforeRev);
    if(input.expect && (input.expect.name && input.expect.name!==nameOf(el) || input.expect.role && input.expect.role!==roleOf(el)))return result('STALE_REF',beforeRev);
    const sensitive=sensitivity(el,nameOf(el));
    if(editsField(input) && sensitive && sensitive!=='personal')return result('NEEDS_USER',beforeRev);
    if(el.localName==='input' && el.type==='file')return result('NEEDS_USER',beforeRev,'upload_requires_takeover');
    if(el.disabled || el.getAttribute('aria-disabled')==='true' || ['fill','type'].includes(input.action) && el.readOnly)return result('DISABLED',beforeRev);
    if(viewOf(el)==='hidden')return result('NOT_VISIBLE',beforeRev);
    if(input.action==='check' && (!/^(checkbox|radio)$/.test((el.control || el).type) || typeof input.checked!=='boolean' || (el.control || el).type==='radio' && !input.checked))return result('INVALID',beforeRev);
    if(['fill','type'].includes(input.action) && (typeof input.text!=='string' || input.text.length>(input.action==='type'?1000:32768) || !el.isContentEditable && !/^(input|textarea)$/.test(el.localName)))return result('INVALID',beforeRev);
    const multiline=el.localName==='textarea' || el.isContentEditable;
    if(input.action==='type' && (/[\r\t]/.test(input.text) || !multiline && input.text.includes('\n')))return result('INVALID',beforeRev);
    if ((input.action === 'click' || input.action === 'press' && input.key === 'Enter') && effectOf(input).code) return result('INVALID',beforeRev);
    const signature=JSON.stringify([roleOf(el),nameOf(el),sensitive,effectSignature(effectOf(input),!!input.approvedSubmit)]);
    el.scrollIntoView({block:'center',inline:'center'});
    await new Promise(resolve=>requestAnimationFrame(resolve));scanCache=null;
    if(!el.isConnected || signature!==JSON.stringify([roleOf(el),nameOf(el),sensitivity(el,nameOf(el)),effectSignature(effectOf(input),!!input.approvedSubmit)]))return result('STALE_REF',beforeRev);
    const hit=hitOf(el);
    if(hit.hit!=='clear')return result(hit.hit==='covered'?'COVERED':'NOT_VISIBLE',beforeRev,hit);
    const ticket=++ticketSequence;
    const old=inputValue(el);
    const noOp=input.action==='check' && !!(el.control || el).checked===input.checked;
    const focusable=el.isContentEditable || el.matches('input:not([type=hidden]),textarea,select,button,a[href],area[href],iframe,object,embed,[tabindex]');
    const route=input.action==='select' || input.action==='press' && !focusable || /^(date|time|datetime-local|month|week|range|color|number)$/.test(el.type) ? 'js' : 'native';
    inputTickets.clear();inputTickets.set(ticket,{el,input,beforeRev,signature,point:hit.point,old,expected:null});
    return {code:'OK',ticket,ref:refOf(el),point:hit.point,viewport:{w:innerWidth,h:innerHeight},route,noOp,multiline};
  }
  function recheckInput(input) {
    scanCache=null;
    const saved=inputTickets.get(input.ticket);
    if(!saved || input.doc!==doc || nativeStopped)return result('STALE_REF',rev);
    const {el}=saved;
    if ((saved.input.action === 'click' || saved.input.action === 'press' && saved.input.key === 'Enter') && effectOf(saved.input).code) return result('STALE_REF',saved.beforeRev);
    if(!el.isConnected || el.ownerDocument!==document || resolve(refOf(el))!==el ||
      el.disabled || el.getAttribute('aria-disabled')==='true' ||
      saved.signature!==JSON.stringify([roleOf(el),nameOf(el),sensitivity(el,nameOf(el)),effectSignature(effectOf(saved.input),!!saved.input.approvedSubmit)]))return result('STALE_REF',saved.beforeRev);
    if(input.focused && deepActive()!==el && !el.contains(deepActive()))return result('STALE_REF',saved.beforeRev);
    const at=deepHit(document,saved.point.x,saved.point.y);
    if(!at || !(at===el || el.contains(at) || at.shadowRoot?.contains(el)))return result('COVERED',saved.beforeRev);
    return {code:'OK',point:saved.point};
  }
  function inputTarget(input) {
    return recheckInput(input).code==='OK' ? inputTickets.get(input.ticket).el : null;
  }
  function inputCaret(input) {
    if(recheckInput({...input,focused:true}).code!=='OK')return result('STALE_REF',rev);
    const saved=inputTickets.get(input.ticket),{el}=saved;
    const replacing=saved.input.action==='fill' || saved.input.clear;
    if(el.isContentEditable) {
      const selection=window.getSelection(),range=document.createRange();range.selectNodeContents(el);
      if(!replacing)range.collapse(false);selection.removeAllRanges();selection.addRange(range);
    } else if(el.setSelectionRange && typeof el.selectionStart==='number')el.setSelectionRange(replacing?0:el.value.length,el.value.length);
    saved.expected=replacing ? saved.input.text : saved.old+saved.input.text;
    // Email fields reject setSelectionRange. Native keys move their caret
    // without assigning a value or skipping the target/focus fences.
    return {code:'OK',...(!el.isContentEditable && typeof el.selectionStart!=='number' ? {key:replacing?'Control+A':'End'} : {})};
  }
  async function finishInput(input) {
    const saved=inputTickets.get(input.ticket);
    if(!saved || input.doc!==doc || nativeStopped)return result('STALE_REF',rev);
    const {el}=saved;
    if(!await settle())return {...result('TIMEOUT',saved.beforeRev),input:'native'};
    inputTickets.delete(input.ticket);
    if(!el.isConnected && !['click','hover'].includes(saved.input.action))return {...result('TIMEOUT',saved.beforeRev),input:'native'};
    if(saved.input.action==='check' && !!(el.control || el).checked!==saved.input.checked)return {...result('INVALID',saved.beforeRev,'check_not_applied'),input:'native'};
    if(saved.expected!==null && inputValue(el)!==saved.expected)return {...result('INVALID',saved.beforeRev,'value_reverted'),input:'native'};
    const newer=snapshot({max_chars:2000,interactive_only:true,since:saved.beforeRev,actionChanges:true});
    return {ok:true,code:'OK',input:'native',beforeRev:saved.beforeRev,afterRev:newer.rev,url:location.href,navigated:false,changedRefs:newer.changedRefs || []};
  }
  function coordinateRef(input) {
    scanCache=null;
    if(input.doc!==doc)return {code:'STALE_REF'};
    if(!Number.isFinite(input.x) || !Number.isFinite(input.y) || input.x<0 || input.y<0 || input.x>=innerWidth || input.y>=innerHeight)return {code:'INVALID'};
    const at=deepHit(document,input.x,input.y);
    if(!at)return {code:'NEEDS_USER'};
    for(let el=at,depth=0;el && depth<100;el=parentOf(el),depth++) {
      const ref=refs.get(el);
      if(ref && interactive(el,roleOf(el)) && viewOf(el)==='visible' && hitOf(el).hit==='clear' && !sensitivity(el,nameOf(el))) {
        // A glyph belongs to its button. An interactive node inside a drawing
        // surface still needs takeover; its coordinates have no stable meaning.
        for(let owner=el;owner;owner=parentOf(owner)) {
          if(/^(canvas|svg|area|embed|object|video)$/.test(owner.localName) || owner.localName==='img' && owner.hasAttribute('usemap'))return {code:'NEEDS_USER'};
        }
        return {code:'OK',ref};
      }
    }
    return {code:'NEEDS_USER'};
  }

''';

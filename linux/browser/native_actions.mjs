// Adapted input ideas: browser-use, Copyright (c) 2024 Gregor Zunic.
// Full MIT notice and source pin: assets/agent_skills/NOTICE.md.
const keyCodes={Enter:13,Tab:9,Escape:27,Backspace:8,Delete:46,ArrowLeft:37,
  ArrowUp:38,ArrowRight:39,ArrowDown:40,Home:36,End:35,PageUp:33,PageDown:34,Space:32};

function keySpec(value) {
  const match=/^(?:(Control|Meta|Shift)\+)?(A|Enter|Tab|Escape|Backspace|Delete|ArrowLeft|ArrowRight|ArrowUp|ArrowDown|Home|End|PageUp|PageDown|Space)$/.exec(value);
  if(!match)return null;
  const [,modifier,name]=match;
  if(modifier && !(modifier==='Shift' && ['Tab','ArrowLeft','ArrowRight','Home','End'].includes(name) || ['Control','Meta'].includes(modifier) && name==='A'))return null;
  if(!modifier && name==='A')return null;
  return {name,key:name==='Space'?' ':name==='A'?'a':name,code:name==='A'?65:keyCodes[name],
    modifiers:modifier==='Control'?2:modifier==='Meta'?4:modifier==='Shift'?8:0};
}

function characterKey(char) {
  const upper=char.toUpperCase();
  const punctuation={' ':['Space',32],';':['Semicolon',186],'=':['Equal',187],',':['Comma',188],'-':['Minus',189],'.':['Period',190],'/':['Slash',191],'`':['Backquote',192],'[':['BracketLeft',219],'\\':['Backslash',220],']':['BracketRight',221],"'":['Quote',222]};
  const [code,vk]=/^[A-Z]$/.test(upper)?['Key'+upper,upper.charCodeAt(0)]:/^[0-9]$/.test(char)?['Digit'+char,char.charCodeAt(0)]:punctuation[char] || ['',0];
  return {key:char,code,windowsVirtualKeyCode:vk,nativeVirtualKeyCode:vk};
}

/** One transport attempt. No fallback after any native input was sent. */
export async function nativeAction({input,call,send,targetObject,isCurrent,validateFrame=async()=>true,onInputDelivered=()=>{},onInputInterrupted=()=>{}}) {
  let dispatched=false,completed=false;
  const refused=code=>({ok:false,code,input:'native',beforeRev:0,afterRev:0,
    url:'',navigated:false,changedRefs:[]});
  const prepared=await call('prepareInput',input);
  if(prepared.code!=='OK')return prepared;
  if(input.action==='type' && (typeof input.text!=='string' || input.text.length>1000 || /[\r\t]/.test(input.text) || !prepared.multiline && input.text.includes('\n')))return refused('INVALID');
  if(prepared.route==='js')return call('act',input);
  if(!await validateFrame(prepared.point))return refused('FRAME_UNAVAILABLE');
  const owner={doc:input.doc,ticket:prepared.ticket};
  const check=async focused=>{
    if(!isCurrent())throw Object.assign(new Error('retired'),{actionCode:'STALE_REF'});
    if(!await validateFrame(prepared.point))throw Object.assign(new Error('frame_changed'),{actionCode:'FRAME_UNAVAILABLE'});
    const answer=await call('recheckInput',{...owner,focused});
    // Stop may win while the page's target reply is still pending.
    if(!isCurrent())throw Object.assign(new Error('retired'),{actionCode:'STALE_REF'});
    if(answer.code!=='OK')throw Object.assign(new Error('target_changed'),{actionCode:answer.code});
  };
  const effect=async(method,args,focused=false,lastInput=false)=>{
    await check(focused);dispatched=true;await send(method,args);
    if(lastInput && !completed){completed=true;onInputDelivered();}
    if(!isCurrent())throw new Error('retired');
  };
  const finish=async()=>{
    const answer=await call('finishInput',owner);
    // A completed click may reach the new world's bridge before finish. Its
    // stale owner is context loss; an explicit timeout is still uncertainty.
    if(completed && !isCurrent() && ['OK','STALE_REF','FRAME_UNAVAILABLE'].includes(answer.code))onInputInterrupted();
    if(dispatched && ['STALE_REF','FRAME_UNAVAILABLE','COVERED','DISABLED','NOT_VISIBLE','NEEDS_USER','NEEDS_NATIVE'].includes(answer.code))return refused('TIMEOUT');
    return isCurrent()?answer:refused(dispatched?'TIMEOUT':'STALE_REF');
  };
  try {
    if(prepared.noOp)return await finish();
    if(['click','check','hover'].includes(input.action)) {
      const point=prepared.point;
      await effect('Input.dispatchMouseEvent',{type:'mouseMoved',...point},false,input.action==='hover');
      if(input.action!=='hover') {
        await effect('Input.dispatchMouseEvent',{type:'mousePressed',...point,button:'left',clickCount:1});
        await effect('Input.dispatchMouseEvent',{type:'mouseReleased',...point,button:'left',clickCount:1},false,true);
      }
    } else if(['fill','type','press'].includes(input.action)) {
      const spec=input.action==='press'?keySpec(input.key):null;
      if(input.action==='press' && !spec)return refused('INVALID');
      await check(false);
      const objectId=await targetObject(owner);
      if(!objectId)return refused('STALE_REF');
      await effect('DOM.focus',{objectId});
      if(input.action==='press') {
        const args={key:spec.key,windowsVirtualKeyCode:spec.code,nativeVirtualKeyCode:spec.code,
          ...(spec.modifiers?{modifiers:spec.modifiers,...(spec.name==='A'?{code:'KeyA'}:{})}:{})};
        // Enter can submit and retire this document on key-down. Retain that
        // receipt so the driver can reconcile navigation without replaying it.
        await effect('Input.dispatchKeyEvent',{type:'keyDown',...args,
          ...(spec.name==='Enter'?{text:'\r',unmodifiedText:'\r'}:spec.name==='Space'?{text:' ',unmodifiedText:' '}:{})},true,spec.name==='Enter');
        await effect('Input.dispatchKeyEvent',{type:'keyUp',...args},spec.name!=='Tab',true);
      } else {
        const caret=await call('inputCaret',owner);
        if(caret.code!=='OK')throw Object.assign(new Error('target_changed'),{actionCode:caret.code});
        const press=async(key,last=false)=>{
          const spec=keySpec(key);
          if(!spec)throw Object.assign(new Error('invalid_caret'),{actionCode:'INVALID'});
          const args={key:spec.key,windowsVirtualKeyCode:spec.code,nativeVirtualKeyCode:spec.code,
            ...(spec.modifiers?{modifiers:spec.modifiers,code:'KeyA'}:{})};
          await effect('Input.dispatchKeyEvent',{type:'keyDown',...args},true);
          await effect('Input.dispatchKeyEvent',{type:'keyUp',...args},true,last);
        };
        if(caret.key)await press(caret.key);
        if(!input.text && (input.action==='fill' || input.clear))await press('Backspace',true);
        if(input.action==='type') {
          // One bulk insert keeps valid schema-sized text within the action
          // bound. A short checked tail still wakes keyup-driven widgets.
          const chars=Array.from(input.text),bulk=chars.slice(0,-3).join(''),tail=chars.slice(-3);
          if(bulk)await effect('Input.insertText',{text:bulk},true,tail.length===0);
          for(let index=0;index<tail.length;index++) {
            const char=tail[index],last=index===tail.length-1;
            if(char==='\n')await effect('Input.insertText',{text:char},true,last);
            else {
              const args=characterKey(char);
              await effect('Input.dispatchKeyEvent',{type:'keyDown',...args},true);
              await effect('Input.dispatchKeyEvent',{type:'char',...args,text:char,unmodifiedText:char},true);
              await effect('Input.dispatchKeyEvent',{type:'keyUp',...args},true,last);
            }
          }
        } else await effect('Input.insertText',{text:input.text},true,true);
      }
    } else return call('act',input);
    return await finish();
  } catch(error) {
    if(completed)onInputInterrupted();
    // A rejected CDP reply does not prove that the browser did nothing.
    return refused(dispatched?'TIMEOUT':error.actionCode || 'STALE_REF');
  }
}

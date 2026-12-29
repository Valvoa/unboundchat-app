// SPDX-License-Identifier: MIT
const hhmm=()=>{const d=new Date();return String(d.getHours()).padStart(2,'0')+':'+String(d.getMinutes()).padStart(2,'0');};
function countWords(blocks){let n=0;for(const b of blocks){if(b.t==='p')n+=b.text.replace(/\*\*|`/g,'').split(/\s+/).filter(Boolean).length;else if(b.t==='ul'||b.t==='ol')n+=b.items.join(' ').replace(/\*\*|`/g,'').split(/\s+/).filter(Boolean).length;else if(b.t==='code')n+=12;else if(b.t==='sources'||b.t==='img')n+=1;}return n;}
const DESKTOP_P=['windows','macos','linux'];
const KONAMI=['ArrowUp','ArrowUp','ArrowDown','ArrowDown','ArrowLeft','ArrowRight','ArrowLeft','ArrowRight','b','a'];

function UBApp({cfg,setCfg,primary}){
  const rootRef=useRef();const form=cfg.form;const desktop=DESKTOP_P.includes(cfg.platform);const layout=form==='phone'?'mobile':'split';
  const [stack,setStack]=useState(()=>[{id:cfg.start||(layout==='mobile'?'list':'home'),k:0}]);
  const [navDir,setNavDir]=useState('fade');
  const [convs,setConvs]=useState(()=>UB_CONVS0.map(c=>({...c,msgs:seedMessages(c)})));
  const [cur,setCur]=useState('prime');
  const [ovs,setOvs]=useState([]);const [toasts,setToasts]=useState([]);
  const [prefs,setPrefsS]=useState({tier:'PRO',model:'claude-sonnet-5',nRun:true,nDetail:false,sound:false,tray:true,autoDel:false,diag:true,zdr:false,lock:true,dev:false,autonomy:'Ask before sending',sysTheme:false});
  const [gen,setGen]=useState({});const [sideCollapsed,setSideCollapsed]=useState(false);
  const bus=useRef({});const seenR=useRef({});const timers=useRef({});const eggs=useRef({v:0});const curRef=useRef(cur);curRef.current=cur;const convsRef=useRef(convs);convsRef.current=convs;
  const width=cfg.w;const autoCol=desktop&&width<900;const col=sideCollapsed||autoCol;

  useEffect(()=>{setStack(s=>{if(layout==='split'){const out=[];for(const r of s){if(r.id==='list')out.push({id:'home',k:r.k});else if(r.id==='chat'){setCur(r.props.id);}else out.push(r);}if(!out.length||(out[0].id!=='home'&&out[0].id!=='onboarding'))out.unshift({id:'home',k:-1});return out;}const out=[];for(const r of s){if(r.id==='home'){out.push({id:'list',k:r.k});if(curRef.current&&s.length===1)out.push({id:'chat',props:{id:curRef.current},k:r.k+.5});}else out.push(r);}return out;});},[layout]);

  const on=useCallback((e,fn)=>{(bus.current[e]=bus.current[e]||new Set()).add(fn);return()=>bus.current[e].delete(fn);},[]);
  const emit=useCallback((e,d)=>{(bus.current[e]||[]).forEach(f=>f(d));},[]);
  const root=()=>rootRef.current;const scale=()=>{const r=rootRef.current;return r?(r.getBoundingClientRect().width/r.offsetWidth)||1:1;};
  const nav={stack,push:(id,props)=>{setNavDir(desktop?'fade':'push');setStack(s=>[...s,{id,props,k:Date.now()}]);},pop:()=>{setNavDir(desktop?'fade':'pop');setStack(s=>s.length>1?s.slice(0,-1):s);},reset:(id,props)=>{setNavDir('fade');setStack([{id,props,k:Date.now()}]);}};
  const closeOv=key=>{setOvs(o=>o.map(x=>x.key===key?{...x,leaving:true}:x));setTimeout(()=>setOvs(o=>o.filter(x=>x.key!==key)),240);};
  const openOv=(kind,id,props={})=>setOvs(o=>[...o,{key:Date.now()+Math.random(),kind,id,props}]);
  const toast=(text,kind='info',icon,action)=>{const k=Date.now()+Math.random();setToasts(t=>[...t.slice(-2),{k,text,kind,icon,action}]);const d=kind==='warn'?4000:action?4000:2000;setTimeout(()=>setToasts(t=>t.map(x=>x.k===k?{...x,out:true}:x)),d);setTimeout(()=>setToasts(t=>t.filter(x=>x.k!==k)),d+240);};
  const patchConv=(id,p)=>setConvs(cs=>cs.map(c=>c.id===id?{...c,...(typeof p==='function'?p(c):p)}:c));
  const patchMsg=(id,mi,fn)=>setConvs(cs=>cs.map(c=>c.id===id?{...c,msgs:c.msgs.map((m,i)=>i===mi?fn(m):m)}:c));
  const openConv=id=>{patchConv(id,{unread:false});if(layout==='mobile'){setNavDir('push');setStack(s=>{const b=s.filter(r=>r.id!=='chat'&&r.id!=='search');return[...b.slice(0,1),{id:'chat',props:{id},k:Date.now()}];});}else{setCur(id);setStack(s=>s[0].id==='home'?[s[0]]:[{id:'home',k:Date.now()}]);}};
  const newChat=()=>{const ex=convsRef.current.find(c=>c.fresh&&!c.msgs.length);const id=ex?ex.id:'n'+Date.now();if(!ex)setConvs(cs=>[{id,title:'New chat',prev:'No messages yet',time:hhmm(),icon:'message-circle',hue:262,msgs:[],model:prefs.model,fresh:true},...cs]);setTimeout(()=>openConv(id),0);};
  const clearT=id=>{(timers.current[id]||[]).forEach(t=>{clearTimeout(t);clearInterval(t);});timers.current[id]=[];};
  const T=(id,t)=>{(timers.current[id]=timers.current[id]||[]).push(t);return t;};
  const stream=(cid,text,opts={},replaceAt)=>{
    const rep=cannedReply(text,opts);const c=convsRef.current.find(x=>x.id===cid);const model=c&&c.model?c.model:prefs.model;
    const blocks=rep.reason?[{t:'reason',secs:rep.reason,steps:['Restating the question to pin down what is being asked.','Listing the constraints that matter and which ones conflict.','Choosing the order that gives a useful answer fastest.']},...rep.blocks]:rep.blocks;
    const total=countWords(blocks);const label=rep.status||(opts.agent?'Planning':opts.web?'Searching the web':null);
    const m0={role:'assistant',model,blocks,status:'wait',label,shown:0,time:hhmm(),fresh:true,revs:replaceAt!=null?[2,2]:undefined};
    let mi;setConvs(cs=>cs.map(x=>{if(x.id!==cid)return x;const msgs=[...x.msgs];if(replaceAt!=null){msgs[replaceAt]=m0;mi=replaceAt;}else{msgs.push(m0);mi=msgs.length-1;}return{...x,msgs};}));
    setGen(g=>({...g,[cid]:true}));clearT(cid);
    T(cid,setTimeout(()=>{const r=rootRef.current;if(!r)return;const bs=r.querySelectorAll('.u-umsg .u-bubble');const w=r.querySelector('.u-amsg:last-child .u-wait, .u-amsg:last-child .u-sender');if(bs.length&&w)trail(r,bs[bs.length-1],w,{ax:.1,ay:.9,bx:.05,by:.5,n:16});},70));
    const startStream=()=>{patchMsg(cid,mi,m=>({...m,status:'stream'}));T(cid,setInterval(()=>{let fin=false;patchMsg(cid,mi,m=>{const s=Math.min(total,m.shown+1+(Math.random()<.4?1:0));if(s>=total)fin=true;return{...m,shown:s};});if(fin){clearT(cid);T(cid,setTimeout(()=>{patchMsg(cid,mi,m=>({...m,status:'done',cost:'$0.00'+(1+Math.floor(Math.random()*8))+'1'}));setGen(g=>({...g,[cid]:false}));setConvs(cs=>cs.map(x=>x.id===cid&&x.fresh?{...x,fresh:false,title:text.slice(0,56)||'New chat'}:x));setTimeout(()=>patchMsg(cid,mi,m=>({...m,fresh:false})),2200);},250));}},42));};
    T(cid,setTimeout(()=>{if(rep.reason){patchMsg(cid,mi,m=>({...m,status:'reason',rsecs:0}));let s=0;T(cid,setInterval(()=>{s++;patchMsg(cid,mi,m=>({...m,rsecs:s}));if(s>=rep.reason){clearT(cid);startStream();}},1000));}else startStream();},opts.research?1800:900));
  };
  const send=(cid,text,opts={})=>{const files=opts.files&&opts.files.length?opts.files.map(f=>({n:f.n,i:f.i,k:/image/.test(f.i)?'vision':'file'})):undefined;const tools=[opts.web&&'web',opts.research&&'research',opts.agent&&'agent'].filter(Boolean);
    patchConv(cid,c=>({msgs:[...c.msgs,{role:'user',text,time:hhmm(),fresh:true,files,tools:tools.length?tools:undefined}],prev:text,time:hhmm()}));
    setConvs(cs=>{const i=cs.findIndex(c=>c.id===cid);if(i<=0)return cs;const c=cs[i];return[c,...cs.slice(0,i),...cs.slice(i+1)];});
    setTimeout(()=>stream(cid,text,opts),120);};
  const stop=cid=>{clearT(cid);setConvs(cs=>cs.map(c=>c.id!==cid?c:{...c,msgs:c.msgs.map((m,i)=>i===c.msgs.length-1&&m.role==='assistant'&&m.status&&m.status!=='done'?{...m,status:'stopped',blocks:m.status==='wait'?[{t:'p',text:'Stopped before the first token.'}]:m.blocks,shown:m.shown}:m)}));setGen(g=>({...g,[cid]:false}));toast('Stopped. Nothing after this point was charged.','info','square');};
  const regen=(cid,mi)=>{const c=convsRef.current.find(x=>x.id===cid);let t='';for(let i=mi-1;i>=0;i--)if(c.msgs[i].role==='user'){t=c.msgs[i].text;break;}stream(cid,t,{},mi);};
  const retry=cid=>{const c=convsRef.current.find(x=>x.id===cid);const last=[...c.msgs].reverse().find(m=>m.role==='user'&&!m.cancelled);setConvs(cs=>cs.map(x=>x.id===cid?{...x,msgs:x.msgs.filter(m=>m.t!=='error')}:x));setTimeout(()=>stream(cid,last?last.text:'',{}),60);};
  const toggleFav=(id,el)=>{const c=convsRef.current.find(x=>x.id===id);patchConv(id,{fav:!c.fav});if(!c.fav){el&&burstAt(rootRef.current,el,{n:14,spread:40,color:'var(--ub-warning)',ax:.9,ay:.3});toast('Added to favorites','ok','star');}else toast('Removed from favorites','info','star');};
  const deleteConv=id=>{const snap=convsRef.current;setConvs(cs=>cs.filter(c=>c.id!==id));if(curRef.current===id)setCur(null);if(layout==='mobile')setStack(s=>s.filter(r=>!(r.id==='chat'&&r.props.id===id)));toast('Chat deleted','info','trash-2',{l:'Undo',on:()=>setConvs(snap)});};
  const setModel=(cid,mid,el)=>{const rr=el&&relRect(rootRef.current,el);if(cid)patchConv(cid,{model:mid});else setPrefsS(p=>({...p,model:mid}));setTimeout(()=>{const r=rootRef.current;const pill=r&&r.querySelector('.u-mpill');if(rr&&pill)trail(r,rr,pill,{ax:.05,ay:.5,bx:.1,by:.5,n:18});},layout==='mobile'?260:120);};
  const openSearch=scope=>layout==='mobile'?nav.push('search',{scope}):openOv('dialog','searchPalette',{scope});
  const openModels=cid=>layout==='mobile'?nav.push('models',{convId:cid}):openOv('dialog','modelsDialog',{convId:cid});
  const foundEgg=(n,msg)=>{window.dispatchEvent(new CustomEvent('ub-egg',{detail:n}));if(msg)toast(msg,'info','sparkles');};
  const egg=n=>{const r=rootRef.current;
    if(n==='logo')foundEgg('logo',eggs.current.logo?null:'You found the escape hatch.'),eggs.current.logo=1;
    if(n==='hop'||n==='night')foundEgg(n);
    if(n==='pull'){rain(r,{n:50});foundEgg('pull','Pixels escaping the bubble.');}
    if(n==='word'){if(eggs.current.w&&Date.now()-eggs.current.w<3000)return;eggs.current.w=Date.now();rain(r,{n:80});emit('logo-scatter');foundEgg('word','Unbound.');}
    if(n==='version'){eggs.current.v++;const v=eggs.current.v;if(prefs.dev){toast('Developer mode is already on','info','code');return;}if(v>=7){setPrefsS(p=>({...p,dev:true}));rain(r,{n:60});foundEgg('version','Developer mode on. Design token gallery unlocked under Data.');}else if(v>=3)toast(`${7-v} more taps to developer mode`,'info','code');}
    if(n==='konami'){const order=ACCENTS.map(a=>a[0]);const start=cfg.accent;order.forEach((a,i)=>setTimeout(()=>setCfg({accent:a}),i*260));setTimeout(()=>setCfg({accent:start}),order.length*260+200);rain(r,{n:70});foundEgg('konami','Prism mode. Every accent, once.');}
  };
  const u={primary,t:(k,v)=>tr(cfg.lang,k,v),lang:cfg.lang,rtl:!!(LANGS.find(l=>l.id===cfg.lang)||{}).rtl,cfg,setCfg,layout,form,desktop,root,scale,nav,convs,setConvs,cur,prefs,setPrefs:p=>setPrefsS(x=>({...x,...p})),gen,sideCollapsed:col,setSideCollapsed,
    sheet:(id,p)=>openOv('sheet',id,p),dialog:(id,p)=>openOv('dialog',id,p),menu:(items,el)=>openOv('menu','menu',{items,anchor:relRect(rootRef.current,el)}),close:closeOv,toast,on,emit,send,stop,regen,retry,patchConv,patchMsg,openConv,newChat,toggleFav,deleteConv,setModel,openSearch,openModels,egg,
    seen:(k,v)=>{if(v)seenR.current[k]=1;return seenR.current[k];}};
  window.__ubLast=u;

  useEffect(()=>{if(!primary)return;let kseq=[];const kd=e=>{const mod=e.metaKey||e.ctrlKey;const tag=(e.target.tagName||'').toLowerCase();
      kseq=[...kseq,e.key].slice(-10);if(kseq.join()===KONAMI.join()){egg('konami');kseq=[];}
      if(mod&&e.key.toLowerCase()==='k'){e.preventDefault();openSearch();}
      else if(mod&&e.key.toLowerCase()==='n'&&desktop){e.preventDefault();newChat();}
      else if(e.key==='Escape'&&tag!=='input'&&tag!=='textarea'){setOvs(o=>{if(o.length){const l=o[o.length-1];closeOv(l.key);}else if(stack.length>1)nav.pop();return o;});}};
    window.addEventListener('keydown',kd);return()=>window.removeEventListener('keydown',kd);},[primary,layout,stack.length,desktop,cfg.accent]);
  useEffect(()=>{const h=e=>{const d=e.detail;if(d.type==='screen'){const base=layout==='mobile'?'list':'home';if(d.id==='list'||d.id==='home')nav.reset(base);else if(d.id==='onboarding')nav.reset('onboarding');else if(layout==='split'&&SUBCAT[d.id]){setOvs([]);setStack([{id:base,k:-1},{id:'settings',props:{sub:d.id,subProps:d.props},k:Date.now()}]);setNavDir('fade');}else{setOvs([]);setStack([{id:base,k:-1},{id:d.id,props:d.props,k:Date.now()}]);setNavDir('push');}}
      if(d.type==='conv'){setOvs([]);if(d.state==='empty'){newChat();return;}if(d.state==='nomodel'){const id='nm'+Date.now();setConvs(cs=>[{id,title:'New chat',prev:'',time:hhmm(),icon:'message-circle',hue:262,msgs:[],model:null,fresh:true},...cs]);setTimeout(()=>openConv(id),0);return;}openConv(d.id);}
      if(d.type==='overlay'){const O=UB_OVERLAYS[d.id];if(d.id==='menu'){const r=rootRef.current;const el=r.querySelector('.u-chead [aria-label="'+tr(cfg.lang,'more')+'"]')||r.querySelector('.u-crow');if(el)el.dispatchEvent(new MouseEvent('contextmenu',{bubbles:true}));return;}if(O)openOv(d.id==='modelsDialog'||d.id==='searchPalette'?'dialog':'sheet',d.id,d.props||{c:convsRef.current[0],m:UB_MODELS[0],p:UB_PROJECTS[0]});}
      if(d.type==='toast')toast(d.text||'Saved','ok','check');
      if(d.type==='fx'){const r=rootRef.current;if(d.name==='logo')emit('logo-replay');if(d.name==='scatter')emit('logo-scatter');if(d.name==='rain')rain(r,{n:70});if(d.name==='send'){const c=layout==='mobile'?null:curRef.current;const id=c||'prime';openConv(id);setTimeout(()=>send(id,'Give me three quick tips for writing clearer emails.',{}),350);}if(d.name==='egg')egg(d.egg);}
    };window.addEventListener('ub-cmd',h);return()=>window.removeEventListener('ub-cmd',h);},[layout,cfg.lang,stack]);

  const top=stack[stack.length-1];
  let body;
  if(top.id==='home')body=<div className="u-split"><Sidebar/><div className="u-main"><ChatView convId={cur}/></div></div>;
  else if(top.id==='chat')body=<ChatView convId={top.props.id} mobile/>;
  else{const S=UB_SCREENS[top.id];body=S?S.render(top.props||{}):<StubPage title={top.id}/>;}
  const sbBg=top.id==='list'||top.id==='onboarding'?'var(--ub-canvas)':'var(--ub-chrome)';
  const hbBg=top.id==='chat'||top.id==='home'?'var(--ub-canvas)':top.id==='list'?'var(--ub-chrome)':'var(--ub-canvas)';
  const phoneP=cfg.platform==='android'||cfg.platform==='ios';
  return <UCtx.Provider value={u}><div ref={rootRef} className="u-app" data-theme={cfg.theme} data-accent={cfg.accent} data-platform={cfg.platform} data-form={desktop?'desktop':form} data-hover={desktop?'':undefined} data-reduced={cfg.reduced?'':undefined} dir={u.rtl?'rtl':'ltr'} lang={cfg.lang} style={{'--sb-bg':sbBg,'--hb-bg':hbBg,'--toastB':top.id==='chat'||top.id==='home'?'150px':'48px'}}>
    {phoneP?<StatusBar/>:<TitleBar/>}
    <div key={top.k+':'+top.id} className={'u-route in-'+navDir}>{body}</div>
    {phoneP&&<div className="u-homebar"><i></i></div>}
    {ovs.map(o=>{const O=UB_OVERLAYS[o.id];return <Frag key={o.key}>{O?O.render({...o.props,u,lang:cfg.lang,close:()=>closeOv(o.key),leaving:o.leaving}):null}</Frag>;})}
    <div className="u-toasts" aria-live="polite">{toasts.map(t=><div key={t.k} className={'u-toast '+t.kind+(t.out?' out':'')} role="status">{t.icon&&<Icon n={t.icon} s={20}/>}<span>{t.text}</span>{t.action&&<button type="button" onClick={()=>{t.action.on();setToasts(x=>x.filter(y=>y.k!==t.k));}}>{t.action.l}</button>}</div>)}</div>
    <div className="u-fx"></div>
  </div></UCtx.Provider>;
}
function StatusBar(){const u=useU();const [t,setT]=useState(hhmm());useEffect(()=>{const i=setInterval(()=>setT(hhmm()),20000);return()=>clearInterval(i);},[]);const ios=u.cfg.platform==='ios';return <div className="u-status" aria-hidden="true">{ios&&u.form==='phone'&&<span className="island"></span>}<span>{t}</span><span className="u-sp"></span><Icon n="signal" s={ios?17:15} sw={2}/><Icon n="wifi" s={ios?17:15} sw={2}/><Icon n="battery-full|battery" s={ios?22:17} sw={1.8}/></div>;}
function TitleBar(){const u=useU();const p=u.cfg.platform;return <div className="u-titlebar" aria-hidden="true">{p==='macos'&&<span className="u-tl"><i style={{background:'#ff5f57'}}></i><i style={{background:'#febc2e'}}></i><i style={{background:'#28c840'}}></i></span>}{p!=='macos'&&<Logo size={16}/>}<span>UnboundChat</span>{p!=='macos'&&<span className="u-winctl"><span><Icon n="minus" s={14}/></span><span><Icon n={p==='linux'?'maximize-2':'square'} s={12}/></span><span><Icon n="x" s={14}/></span></span>}</div>;}
Object.assign(window,{UBApp});

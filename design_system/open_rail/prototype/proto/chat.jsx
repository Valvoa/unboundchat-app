// SPDX-License-Identifier: MIT
/* ================= conversations list ================= */
function Inl({text}){const parts=String(text).split(/(`[^`]+`|\*\*[^*]+\*\*|\[\d+\])/g);return parts.map((p,i)=>{if(/^`[^`]+`$/.test(p))return <code className="u-icode" key={i}>{p.slice(1,-1)}</code>;if(/^\*\*[^*]+\*\*$/.test(p))return <strong key={i}>{p.slice(2,-2)}</strong>;if(/^\[\d+\]$/.test(p))return <sup className="u-cite" key={i} data-cite={p.slice(1,-1)}>{p.slice(1,-1)}</sup>;return p;});}
function convTile(c){return{'--tile':`oklch(0.68 0.13 ${c.hue})`};}

function ConvRow({c,sel,dense,i,swipe,onOpen}){
  const u=useU();const ref=useRef();const [dx,setDx]=useState(0);const [drag,setDrag]=useState(false);const st=useRef(null);const lp=useRef();
  const menu=()=>u.menu(convMenuItems(u,c),ref.current);
  const pd=e=>{st.current={x:e.clientX,y:e.clientY,m:false,sc:u.scale()};lp.current=setTimeout(()=>{if(st.current&&!st.current.m){st.current.lp=true;navigator.vibrate&&navigator.vibrate(10);menu();}},520);};
  const pm=e=>{const s=st.current;if(!s)return;const x=(e.clientX-s.x)/s.sc,y=(e.clientY-s.y)/s.sc;if(!s.m&&(Math.abs(x)>8||Math.abs(y)>8)){s.m=true;clearTimeout(lp.current);s.h=swipe&&Math.abs(x)>Math.abs(y);if(s.h){setDrag(true);e.currentTarget.setPointerCapture(e.pointerId);}}if(s.h)setDx(Math.max(-140,Math.min(140,x)));};
  const pu=()=>{clearTimeout(lp.current);const s=st.current;st.current=null;if(!s)return;if(s.h){setDrag(false);const fwd=u.rtl?-dx:dx;if(fwd>90){u.toggleFav(c.id,ref.current);}else if(fwd<-90){u.deleteConv(c.id);}setDx(0);return;}if(!s.m&&!s.lp)onOpen(c.id);};
  const fwd=u.rtl?-dx:dx;
  return <div className="u-crow-w" style={{'--i':i}}>
    {swipe&&dx!==0&&<div className={'u-swbg '+(fwd>0?'fav':'del')+(Math.abs(dx)>90?' armed':'')} style={{flexDirection:fwd>0?'row':'row-reverse'}}><span><Icon n="star" s={18} fill={fwd>0&&Math.abs(dx)>90?'currentColor':undefined}/>{c.fav?'Unfavorite':'Favorite'}</span><span><Icon n="trash-2" s={18}/>Delete</span></div>}
    <div ref={ref} role="button" tabIndex={0} aria-current={sel?'page':undefined} className={'u-crow'+(sel?' sel u-rail':'')+(c.unread?' unread':'')+(drag?' dragging':' snap')} style={{transform:dx?`translateX(${dx}px)`:undefined}}
      onPointerDown={pd} onPointerMove={pm} onPointerUp={pu} onPointerCancel={()=>{clearTimeout(lp.current);st.current=null;setDx(0);setDrag(false);}} onContextMenu={e=>{e.preventDefault();clearTimeout(lp.current);st.current=null;menu();}} onKeyDown={e=>{if(e.key==='Enter')onOpen(c.id);if(e.key==='ContextMenu')menu();}}>
      <span className="u-ctile" style={convTile(c)}><Icon n={c.icon} s={dense?17:21} sw={1.7}/>{c.unread&&<i className="dot"></i>}</span>
      <span className="u-ctext"><div className="u-ctitle">{c.title}</div><div className="u-cprev">{c.prev}</div></span>
      <span className="u-ctime">{c.fav&&<Icon n="star" s={10} fill="currentColor" className="st"/>}{c.time}</span>
    </div>
  </div>;
}
function convMenuItems(u,c){return[{i:'pencil',l:'Rename',on:()=>u.dialog('rename',{c})},{i:'star',l:c.fav?'Remove from favorites':'Add to favorites',on:()=>u.toggleFav(c.id)},{i:'folder-input|folder',l:'Move to folder',on:()=>u.sheet('moveFolder',{c})},{i:'briefcase',l:'Add to project',on:()=>u.sheet('projectPicker',{c})},{i:'download',l:'Export',on:()=>u.sheet('export',{c})},'-',{i:'trash-2',l:'Delete',danger:true,on:()=>u.deleteConv(c.id)}];}

function Filters({f,setF,dense}){
  const u=useU();const cs=u.convs;const n=x=>cs.filter(x).length;
  const rows=[{id:'all',i:'messages-square|message-square',l:u.t('allChats'),n:cs.length},{id:'fav',i:'star',l:u.t('favorites'),n:n(c=>c.fav)},...UB_FOLDERS.map(fd=>({id:fd.id,i:f===fd.id?'folder-open':'folder',l:fd.name,n:n(c=>c.folder===fd.id),folder:1})),{id:'projects',i:'briefcase',l:u.t('projects'),n:UB_PROJECTS.length,nav:1}];
  return <div className="u-filters" role="tablist">{rows.map(r=><button key={r.id} type="button" role="tab" aria-selected={f===r.id} className={'u-filter u-ix'+(f===r.id?' on':'')} onClick={()=>{if(r.nav){u.nav.push('projects');return;}if(r.folder&&u.layout==='mobile'&&UB_SCREENS.folderContents){u.nav.push('folderContents',{id:r.id});return;}setF(r.id);}}><Icon n={r.i} s={18}/><span style={{overflow:'hidden',textOverflow:'ellipsis',whiteSpace:'nowrap'}}>{r.l}</span><span className="cnt">{r.n}</span></button>)}</div>;
}
function useFiltered(f){const u=useU();return u.convs.filter(c=>f==='all'?true:f==='fav'?c.fav:c.folder===f);}

function ConvRows({f,dense,swipe,animate}){
  const u=useU();const list=useFiltered(f);
  return <div className={(dense?'dense ':'')+(animate?'u-stag':'')} role="list">{list.length?list.map((c,i)=><ConvRow key={c.id} c={c} i={i} dense={dense} swipe={swipe} sel={u.layout!=='mobile'&&u.cur===c.id} onOpen={u.openConv}/>):<div className="u-nores"><Icon n="star" s={28}/>Nothing here yet.</div>}</div>;
}
function UserFoot(){const u=useU();return <div className="u-ufoot"><span className="u-avatar">A</span><span className="u-sp"><div className="nm">Alex Horvat</div><div className="pl"><i className="u-sync"></i>{u.prefs.tier==='PRO'?'Pro · synced':'Free · local only'}</div></span><Btn kind="icon" label={u.t('settings')} onClick={()=>u.nav.push('settings')}><Icon n="settings" s={20}/></Btn></div>;}

function MobileList(){
  const u=useU();const [f,setF]=useState('all');const first=useRef(!u.seen('list'));const sc=useRef();const pull=useRef({a:0,t:0});const [pullY,setPullY]=useState(0);const ts=useRef(null);
  useEffect(()=>{u.seen('list',1);},[]);
  const wheel=e=>{if(sc.current.scrollTop>0||e.deltaY>=0)return;const p=pull.current,now=Date.now();if(now-p.t>900)p.a=0;p.t=now;p.a+=-e.deltaY;if(p.a>900){p.a=0;u.egg('pull');}};
  const tsd=e=>{if(sc.current.scrollTop<=0)ts.current=e.touches[0].clientY;};
  const tsm=e=>{if(ts.current==null)return;const d=(e.touches[0].clientY-ts.current)/u.scale();setPullY(Math.max(0,Math.min(120,d*.5)));};
  const tse=()=>{if(pullY>=110)u.egg('pull');ts.current=null;setPullY(0);};
  return <div className="u-list">
    <header className="u-lhead"><h1>UnboundChat</h1><span className="u-sp"></span>{u.prefs.tier&&<span className={'u-tier '+(u.prefs.tier==='PRO'?'pro':'free')}>{u.prefs.tier}</span>}<Logo size={48} intro={first.current} egg/></header>
    <div className="u-lact"><button type="button" className="u-newchat u-ix" onClick={u.newChat}><Icon n="plus" s={18}/>{u.t('newChat')}</button><button type="button" className="u-searchbtn u-ix" onClick={()=>u.openSearch()}><Icon n="search" s={18}/>{u.t('search')}</button></div>
    <div className="u-lscroll" ref={sc} onWheel={wheel} onTouchStart={tsd} onTouchMove={tsm} onTouchEnd={tse}>
      {pullY>0&&<div className="u-pull" style={{height:pullY}}><Logo size={Math.min(40,pullY*.4)}/></div>}
      <div style={{transform:pullY?`translateY(${pullY}px)`:undefined,transition:pullY?'none':'transform var(--ub-duration-slow) var(--ub-ease-spring)'}}>
        <Filters f={f} setF={setF}/><SecHead>{u.t('recent')}</SecHead><ConvRows f={f} swipe animate={first.current}/>
        <div style={{height:24}}></div>
      </div>
    </div>
    <UserFoot/>
  </div>;
}

function Sidebar(){
  const u=useU();const [f,setF]=useState('all');const col=u.sideCollapsed;const first=useRef(!u.seen('side'));useEffect(()=>{u.seen('side',1);},[]);
  const kbd=u.cfg.platform==='macos'?'⌘K':'Ctrl K';
  if(col)return <aside className="u-side col" aria-label="Conversations"><div className="u-srail">
    <Logo size={32} egg/><div className="sep"></div>
    <Btn kind="ghost" label={u.t('newChat')} onClick={u.newChat} className="on"><Icon n="plus" s={20}/></Btn>
    <Btn kind="icon" label={u.t('search')+' ('+kbd+')'} onClick={()=>u.openSearch()}><Icon n="search" s={20}/></Btn>
    <div className="sep"></div>
    {u.convs.slice(0,9).map(c=><button key={c.id} type="button" title={c.title} aria-label={c.title} className={'u-ix'+(u.cur===c.id?' u-rail':'')} style={{position:'relative',padding:'2px 12px'}} onClick={()=>u.openConv(c.id)}><span className="u-ctile" style={{...convTile(c),width:36,height:36}}><Icon n={c.icon} s={18}/>{c.unread&&<i className="dot"></i>}</span></button>)}
    <span className="u-sp"></span>
    <Btn kind="icon" label="Expand sidebar" onClick={()=>u.setSideCollapsed(false)}><Icon n="panel-left-open|panel-left" s={20} className="u-flip"/></Btn>
    <Btn kind="icon" label={u.t('settings')} onClick={()=>u.nav.push('settings')}><Icon n="settings" s={20}/></Btn>
  </div></aside>;
  return <aside className={'u-side'+(u.form==='tablet'||u.form==='fold'?' tab':'')} aria-label="Conversations"><div className="u-side-in">
    <div className="u-shead"><Logo size={32} intro={first.current} egg/><b>UnboundChat</b><span className="u-sp"></span>{u.prefs.tier&&<span className={'u-tier '+(u.prefs.tier==='PRO'?'pro':'free')}>{u.prefs.tier}</span>}{u.desktop&&<Btn kind="icon" label="Collapse sidebar" onClick={()=>u.setSideCollapsed(true)}><Icon n="panel-left-close|panel-left" s={18} className="u-flip"/></Btn>}</div>
    <div className="u-lact"><button type="button" className="u-newchat u-ix" onClick={u.newChat}><Icon n="plus" s={18}/>{u.t('newChat')}<span className="u-kbd" style={{marginInlineStart:8,color:'var(--ub-accent-ink)',borderColor:'var(--ub-accent-border)'}}>{u.cfg.platform==='macos'?'⌘N':'Ctrl N'}</span></button><button type="button" className="u-searchbtn u-ix" onClick={()=>u.openSearch()}><Icon n="search" s={18}/>{u.t('search')}{u.desktop&&<span className="u-kbd">{kbd}</span>}</button></div>
    {u.prefs.tier!=='PRO'&&<div className="u-nudge u-open" role="button" tabIndex={0} onClick={()=>u.sheet('upgrade')}><OpenPx/><Icon n="sparkles" s={18} style={{color:'var(--ub-warning)',flex:'none'}}/><span><b>Try Pro free for 30 days</b>Sync, agent, web search, backups</span></div>}
    <div className="u-lscroll" style={{'--row-bg':'transparent'}}><Filters f={f} setF={setF} dense/><SecHead>{u.t('recent')}</SecHead><ConvRows f={f} dense animate={first.current}/><div style={{height:16}}></div></div>
    <UserFoot/>
  </div></aside>;
}

/* ================= chat ================= */
function ChatHeader({c,mobile}){
  const u=useU();const pill=useRef();const m=c.model&&c.model!=='hermes'?UB_MODEL(c.model):null;const [flash,setFlash]=useState(false);const lk=useRef(c.model);const [newLbl,setNewLbl]=useState(false);
  useEffect(()=>{if(lk.current!==c.model){lk.current=c.model;setNewLbl(true);setFlash(true);const t=setTimeout(()=>{setFlash(false);setNewLbl(false);},700);return()=>clearTimeout(t);}},[c.model]);
  useEffect(()=>u.on('pill-el',cb=>cb(pill.current)),[]);
  const proj=c.project&&UB_PROJECTS.find(p=>p.id===c.project);
  const more=e=>u.menu([{i:'pencil',l:'Rename',on:()=>u.dialog('rename',{c})},{i:'star',l:c.fav?'Remove from favorites':'Add to favorites',on:()=>u.toggleFav(c.id)},{i:'folder-input|folder',l:'Move to folder',on:()=>u.sheet('moveFolder',{c})},{i:'briefcase',l:'Add to project',on:()=>u.sheet('projectPicker',{c})},{i:'bot',l:'Agent settings',on:()=>u.sheet('agentChatSettings',{c})},{i:'history',l:'Agent runs',on:()=>u.sheet('agentRunHistory',{c})},{i:'images|image',l:'Image gallery',on:()=>u.nav.push('gallery')},{i:'download',l:'Export',on:()=>u.sheet('export',{c})},{i:'info',l:'Technical info',on:()=>u.sheet('techInfo',{c})},'-',{i:'trash-2',l:'Delete chat',danger:true,on:()=>u.deleteConv(c.id)}],e.currentTarget);
  if(c.kind==='hermes')return <header className={'u-chead'+(mobile?' back':'')}>{mobile&&<Btn kind="icon" label={u.t('back')} onClick={u.nav.pop}><Icon n="arrow-left" s={20} className="u-flip"/></Btn>}<PTile p="hermes" s={28}/><span style={{minWidth:0,paddingInlineStart:8,flex:1}}><div style={{fontSize:14,fontWeight:600,whiteSpace:'nowrap',overflow:'hidden',textOverflow:'ellipsis'}}>Hermes · home server</div><div style={{fontSize:11,color:'var(--ub-success)',display:'flex',alignItems:'center',gap:6}}><i className="u-sync"></i>connected · catching up</div></span><Btn kind="ghost" label="Hermes commands" onClick={()=>u.sheet('hermesHelp')}><Icon n="slash|terminal" s={20}/></Btn><Btn kind="ghost" label={u.t('search')} onClick={()=>u.openSearch(c.id)}><Icon n="search" s={20}/></Btn></header>;
  return <header className={'u-chead'+(mobile?' back':'')}>
    {mobile&&<Btn kind="icon" label={u.t('back')} onClick={u.nav.pop}><Icon n="arrow-left" s={20} className="u-flip"/></Btn>}
    <button ref={pill} type="button" className={'u-mpill u-ix'+(flash?' flash':'')} onClick={()=>u.openModels(c.id)} aria-label={'Model: '+(m?m.name:'none')}>{m?<PTile p={m.prov} s={22}/>:<span className="u-ptile" style={{width:22,height:22,borderRadius:8,background:'var(--ub-surface-raised)'}}><Icon n="cpu" s={13}/></span>}<span key={c.model} className={'lbl'+(newLbl?' new':'')}>{m?<Frag>{m.name} <span>· {provName(m)}</span></Frag>:'Choose a model'}</span><Icon n="chevron-down" s={16} style={{color:'var(--ub-text-tertiary)',flex:'none'}}/></button>
    <span className="u-sp"></span>
    {proj&&<button type="button" className="u-pchip u-ix" onClick={()=>u.sheet('projectFiles',{p:proj})}><Icon n="briefcase" s={13}/><span>{proj.name}</span></button>}
    <Btn kind="ghost" label={u.t('search')} onClick={()=>u.openSearch(c.id)}><Icon n="search" s={20}/></Btn>
    <Btn kind="ghost" label={u.t('more')} onClick={more}><Icon n="ellipsis-vertical|more-vertical" s={20}/></Btn>
  </header>;
}

function PixelReveal({play}){const ref=useRef();useEffect(()=>{const c=ref.current;if(!c)return;const ctx=c.getContext('2d');const W=c.width=c.clientWidth,H=c.height=c.clientHeight;const s=14;const cells=[];for(let y=0;y<H;y+=s)for(let x=0;x<W;x+=s)cells.push([x,y,Math.random()]);const bg=getComputedStyle(c).getPropertyValue('--ub-surface-raised').trim();const ac=getComputedStyle(c).getPropertyValue('--ub-accent').trim();if(!play||isReduced(c.closest('.u-app'))){ctx.clearRect(0,0,W,H);return;}let st=null,raf;const f=ts=>{if(!st)st=ts;const t=(ts-st)/1600;ctx.clearRect(0,0,W,H);for(const [x,y,r] of cells){const k=t*1.25-r*.9-(y/H)*.35;if(k>=.2)continue;ctx.globalAlpha=1;ctx.fillStyle=k>0?ac:bg;ctx.globalAlpha=k>0?1-k*5:1;ctx.fillRect(x,y,s-1,s-1);}if(t<1.2)raf=requestAnimationFrame(f);};raf=requestAnimationFrame(f);return()=>cancelAnimationFrame(raf);},[play]);return <canvas ref={ref}></canvas>;}

function CodeBlock({b,fresh}){const u=useU();const [wrap,setWrap]=useState(false);const [ok,setOk]=useState(false);return <div className={'u-code'+(wrap?' wrap':'')+(fresh?' new':'')}><div className="u-code-h"><span className="u-sp">{b.lang}</span><button type="button" className="u-ix" aria-label="Wrap lines" aria-pressed={wrap} onClick={()=>setWrap(!wrap)}><Icon n="wrap-text" s={16}/></button><button type="button" className="u-ix" aria-label="Copy code" onClick={e=>{setOk(true);burstAt(u.root(),e.currentTarget,{n:8,spread:24,color:'var(--ub-success)'});u.toast('Code copied','ok','check');setTimeout(()=>setOk(false),1400);}}>{ok?<Icon key="k" n="check" s={16} className="u-swap" style={{color:'var(--ub-success)'}}/>:<Icon key="c" n="copy" s={16}/>}</button></div><pre>{fresh?b.code.split('\n').map((l,i)=><span key={i} style={{'--i':i}}>{l||' '}</span>):b.code}</pre></div>;}

function Reason({b,live,secs}){const u=useU();const [open,setOpen]=useState(!!live);useEffect(()=>{if(!live)setOpen(false);},[live]);return <div className={'u-reason'+(open?' open':'')}><button type="button" className="u-reason-h u-ix" aria-expanded={open} onClick={()=>setOpen(!open)}><span className="nd" style={live?{animation:'halo 1s infinite'}:undefined}></span>{live?<Frag>{u.t('thinking')}… <span className="u-mono">{secs}s</span></Frag>:u.t('thought',{n:b.secs})}<Icon n="chevron-right" s={14} className="u-flip"/></button><div className="u-reason-b"><div><ol>{b.steps.map((s,i)=><li key={i}>{s}</li>)}</ol></div></div></div>;}

function AgentBlock({b,c,mi}){const u=useU();return <div className="u-agentcard"><div style={{display:'flex',alignItems:'center',gap:8,marginBottom:8}}><span className="u-tag acc">agent run</span><span style={{fontSize:12,color:'var(--ub-text-tertiary)'}}>Claude Sonnet 5 · 4 tools</span><span className="u-sp"></span><button type="button" className="u-act u-ix" onClick={()=>u.sheet('agentRunDetail',{c})}><Icon n="list-tree|list" s={14}/>Details</button></div><ol className="u-tl-steps">{b.steps.map((s,i)=><li key={i} className={s.s}><span className="nd"></span><code>{s.k}</code><span style={{minWidth:0}}>{s.l}</span></li>)}</ol></div>;}
function ApprovalBlock({b,c,mi}){const u=useU();const ref=useRef();const st=b.state;
  const act=ok=>{u.patchMsg(c.id,mi,m=>({...m,blocks:m.blocks.map(x=>x.t==='approval'?{...x,state:ok?'sent':'denied'}:x.t==='agent'?{...x,steps:x.steps.map(s=>s.k==='gmail.send'?{...s,s:ok?'done':'wait',l:ok?'sent to ana.landlord@example.com':'denied by you'}:s)}:x)}));if(ok){burstAt(u.root(),ref.current,{n:18,spread:60,color:'var(--ub-success)'});u.toast('Email sent','ok','check');}else u.toast('The agent will not send it','info','ban');};
  return <div ref={ref} className={'u-approve'+(st?'':' u-open hot')} style={st?{boxShadow:'inset 0 0 0 1px var(--ub-border-subtle)'}:undefined}>{!st&&<OpenPx/>}<div style={{display:'flex',alignItems:'center',gap:8}}><Icon n={st==='sent'?'circle-check|check-circle':st==='denied'?'ban':'shield-alert|shield'} s={18} style={{color:st==='sent'?'var(--ub-success)':'var(--ub-warning)'}}/><b style={{fontSize:13.5}}><span className="u-mono" style={{fontSize:12}}>{b.tool}</span> {st==='sent'?'sent':st==='denied'?'denied':'needs your approval'}</b></div><dl><dt>to</dt><dd>{b.to}</dd><dt>subject</dt><dd>{b.subject}</dd><dt>body</dt><dd style={{color:'var(--ub-text-secondary)'}}>{b.body}</dd></dl>{!st&&<div style={{display:'flex',gap:8,flexWrap:'wrap'}}><button type="button" className="u-dbtn primary u-ix" onClick={()=>act(true)}><Icon n="check" s={16}/>Approve</button><button type="button" className="u-dbtn ghost u-ix" onClick={()=>act(false)}>Deny</button><span className="u-sp"></span><button type="button" className="u-act u-ix" onClick={()=>u.sheet('agentAutonomy')}><Icon n="sliders-horizontal" s={14}/>Autonomy</button></div>}<p style={{fontSize:11.5,color:'var(--ub-text-tertiary)'}}>Change one character and it asks again.</p></div>;}

function Blocks({m,c,mi,fresh}){
  const u=useU();const streaming=m.status==='stream';let budget=streaming?m.shown:Infinity;const out=[];
  const words=s=>s.replace(/\*\*|`/g,'').split(/(\s+)/);
  for(let bi=0;bi<m.blocks.length;bi++){const b=m.blocks[bi];if(budget<=0)break;const k=bi;
    if(b.t==='p'){if(streaming){const w=words(b.text);const take=[];let n=0;for(const x of w){if(/\s/.test(x)){take.push(x);continue;}if(n>=budget)break;take.push(x);n++;}budget-=n;out.push(<p key={k}>{take.map((x,i)=>/\s/.test(x)?x:<span key={i} className="u-w">{x}</span>)}{budget<=0&&<span className="u-cursor"></span>}</p>);}else out.push(<p key={k}><Inl text={b.text}/></p>);}
    else if(b.t==='ul'||b.t==='ol'){const L=b.t;const items=[];for(let ii=0;ii<b.items.length;ii++){if(budget<=0)break;if(streaming){const w=words(b.items[ii]);const take=[];let n=0;for(const x of w){if(/\s/.test(x)){take.push(x);continue;}if(n>=budget)break;take.push(x);n++;}budget-=n;items.push(<li key={ii}>{take.map((x,i)=>/\s/.test(x)?x:<span key={i} className="u-w">{x}</span>)}{budget<=0&&<span className="u-cursor"></span>}</li>);}else items.push(<li key={ii}><Inl text={b.items[ii]}/></li>);}out.push(React.createElement(L,{key:k},items));}
    else if(b.t==='code'){budget-=12;out.push(<CodeBlock key={k} b={b} fresh={fresh||streaming}/>);}
    else if(b.t==='reason'){out.push(<Reason key={k} b={b} live={m.status==='reason'} secs={m.rsecs||0}/>);}
    else if(b.t==='sources'){budget-=1;out.push(<div key={k} className="u-srcs">{b.items.map(s=><button type="button" key={s.n} className="u-src u-ix" onClick={()=>u.toast('Opens '+s.h+' in your browser','info','external-link')}><b>{s.n}</b><span>{s.h}</span></button>)}</div>);}
    else if(b.t==='img'){budget-=1;out.push(<button type="button" key={k} className="u-img" onClick={()=>u.sheet('imageView',{label:b.label})} aria-label="Open image"><span>{b.label}</span><PixelReveal play={fresh}/></button>);}
    else if(b.t==='agent')out.push(<AgentBlock key={k} b={b} c={c} mi={mi}/>);
    else if(b.t==='approval')out.push(<ApprovalBlock key={k} b={b} c={c} mi={mi}/>);
    else if(b.t==='tool')out.push(<div key={k} className="u-wait" style={{fontStyle:'normal',fontFamily:'var(--ub-font-mono)',fontSize:12}}><Icon n="globe" s={14} style={{color:'var(--ub-accent-ink)'}}/>{b.l}</div>);
    else if(b.t==='choices')out.push(<div key={k} style={{display:'flex',gap:8,flexWrap:'wrap'}}>{b.items.map(x=><button type="button" key={x} className="u-pill u-ix" onClick={()=>u.send(c.id,x)}>{x}</button>)}</div>);
  }
  return <div className="u-body">{out}</div>;
}

function MsgActions({m,c,mi,user}){
  const u=useU();const [copied,setCopied]=useState(false);const [reading,setReading]=useState(false);const lbl=u.form!=='phone';
  const A=({i,l,on,act,cls})=><button type="button" className={'u-act u-ix'+(act?' on':'')} aria-label={l} title={lbl?undefined:l} onClick={on}>{i}{lbl&&<span>{l}</span>}</button>;
  const copy=e=>{setCopied(true);burstAt(u.root(),e.currentTarget,{n:8,spread:22,color:'var(--ub-success)',ax:.2});u.toast('Copied to clipboard','ok','check');setTimeout(()=>setCopied(false),1400);};
  const ci=copied?<Icon key="k" n="check" s={14} className="u-swap" style={{color:'var(--ub-success)'}}/>:<Icon key="c" n="copy" s={14}/>;
  if(user)return <div className="u-acts"><A i={<Icon n="pencil" s={14}/>} l={u.t('edit')} on={()=>u.emit('compose',{text:m.text})}/><A i={ci} l={u.t('copy')} on={copy}/></div>;
  return <div className="u-acts">
    <A i={<Icon n="refresh-cw" s={14}/>} l={u.t('regen')} on={()=>u.regen(c.id,mi)}/>
    <A i={reading?<span className="u-eq" aria-hidden="true"><i></i><i></i><i></i></span>:<Icon n="volume-2" s={14}/>} l={u.t('read')} act={reading} on={()=>{setReading(!reading);if(!reading)setTimeout(()=>setReading(false),5000);}}/>
    <A i={ci} l={u.t('copy')} on={copy}/>
    <A i={<Icon n="share-2" s={14}/>} l={u.t('share')} on={()=>u.sheet('share',{c})}/>
    <A i={<Icon n="flag" s={14}/>} l={u.t('report')} on={()=>u.dialog('report',{c})}/>
    <A i={<Icon n="info" s={14}/>} l={u.t('info')} on={()=>u.sheet('msgInfo',{m})}/>
  </div>;
}

function Msg({m,c,mi,isLast}){
  const u=useU();
  if(m.sep)return <div className="u-daysep">{m.sep}</div>;
  if(m.t==='error')return <div className="u-banner err" role="alert" style={{margin:'16px 0'}}><Icon n="circle-alert|alert-circle" s={18} style={{flex:'none',marginTop:1}}/><span className="u-sp">{m.text}</span><button type="button" className="u-dbtn u-ix" onClick={()=>u.retry(c.id)}>Retry</button></div>;
  if(m.role==='user')return <div className="u-umsg" data-mi={mi}>
    {m.files&&<div className="u-uatt">{m.files.map(f=><span key={f.n} className="u-fchip"><Icon n={f.i} s={20}/><span>{f.n}</span><span className="u-tag" style={{marginInlineStart:2}}>{f.k}</span></span>)}</div>}
    <div className={'u-bubble'+(m.cancelled?' cancel':'')+(m.fresh?' new':'')}>{m.text}</div>
    <div className="u-mtime">{m.tools&&m.tools.map(t=><span key={t} className="u-tag acc">{t==='web'?'web search':t==='research'?'deep research':'agent'}</span>)}{m.cancelled&&<span className="u-tag">cancelled</span>}{m.time}</div>
    {!m.cancelled&&isLast&&<MsgActions m={m} c={c} mi={mi} user/>}
  </div>;
  const mod=m.model==='hermes'?{name:'Hermes · home server',prov:'hermes'}:UB_MODEL(m.model);
  return <div className="u-amsg" data-mi={mi}>
    <div className="u-sender"><PTile p={mod.prov} s={22}/><span>{mod.name}</span>{m.status==='stopped'&&<span className="u-tag">stopped</span>}</div>
    {(m.status==='wait')?<div className="u-wait" aria-live="polite"><span className="u-wait3"><i></i><i></i><i></i></span>{m.label||u.t('thinking')}…</div>:<Blocks m={m} c={c} mi={mi} fresh={m.fresh}/>}
    {(!m.status||m.status==='done'||m.status==='stopped')&&<Frag><div className="u-mtime">{m.time}{m.revs&&<span className="u-revs"><button type="button" aria-label="Previous version" onClick={()=>u.sheet('revisionCompare',{c})}><Icon n="chevron-left" s={14} className="u-flip"/></button>{m.revs[0]}/{m.revs[1]}<button type="button" aria-label="Next version" onClick={()=>u.sheet('revisionCompare',{c})}><Icon n="chevron-right" s={14} className="u-flip"/></button></span>}{m.cost&&<span>{m.cost}</span>}</div><MsgActions m={m} c={c} mi={mi}/></Frag>}
  </div>;
}

function EmptyChat({c}){
  const u=useU();const h=new Date().getHours();const g=h<5?'night':h<12?'morning':h<18?'afternoon':'evening';const head=u.t(g);
  useEffect(()=>{if(g==='night')u.egg('night');},[]);
  if(!c.model&&c.kind!=='hermes')return <div className="u-empty"><div className="u-empty-in" style={{textAlign:'center',display:'flex',flexDirection:'column',alignItems:'center',gap:12}}><Logo size={72} alive/><h2 className="ub-text-title-large">Pick a model to start</h2><p className="ub-text-body-medium" style={{color:'var(--ub-text-tertiary)'}}>Choose any model your keys can reach. You can switch mid-chat.</p><button type="button" className="u-cta u-ix" onClick={()=>u.openModels(c.id)}><Icon n="cpu" s={18}/>Choose a model</button></div></div>;
  return <div className="u-empty"><PixelField n={22}/><div className="u-empty-in">
    <h2 className="u-greet" aria-label={head+', Alex'}><SplitChars text={head+', '}/><em><SplitChars text={g==='night'?'Alex?':'Alex'} base={head.length+2}/></em></h2>
    <p className="u-greet-sub">{g==='night'?'The models never sleep either. What is keeping you up?':u.t('greetSub')}</p>
    <div className="u-sugs u-stag">{UB_SUGGEST.map((s,i)=><button type="button" key={i} style={{'--i':i+8}} className="u-sug u-ix" onClick={()=>u.emit('compose',{text:s.p,tool:s.tool})}><span className="ic"><Icon n={s.i} s={16}/></span><b>{s.t}</b><small>{s.d}</small></button>)}</div>
  </div></div>;
}

function ChatView({convId,mobile}){
  const u=useU();const c=u.convs.find(x=>x.id===convId);const sc=useRef();const root=useRef();const [far,setFar]=useState(false);const [compH,setCompH]=useState(150);
  const msgs=c?c.msgs:[];const lastSig=msgs.length+':'+(msgs.length&&msgs[msgs.length-1].shown)+':'+(msgs.length&&msgs[msgs.length-1].status);
  useLayoutEffect(()=>{const s=sc.current;if(s)s.scrollTop=s.scrollHeight;},[convId]);
  useEffect(()=>{const s=sc.current;if(!s)return;if(s.scrollHeight-s.scrollTop-s.clientHeight<260)s.scrollTo({top:s.scrollHeight,behavior:isReduced(u.root())?'auto':'smooth'});},[lastSig]);
  if(!c)return <div className="u-chat"><div className="u-stub"><Logo size={64} alive/><h2>Pick a chat</h2><p>Or start a new one.</p><button type="button" className="u-cta u-ix" onClick={u.newChat}><Icon n="plus" s={18}/>{u.t('newChat')}</button></div></div>;
  const empty=!msgs.length;const gen=u.gen[c.id];
  return <div className="u-chat" ref={root} style={{'--compH':compH+'px'}}>
    <ChatHeader c={c} mobile={mobile}/>
    <div style={{position:'relative',flex:1,minHeight:0,display:'flex',flexDirection:'column'}}>
      {empty?<EmptyChat c={c}/>:<div className="u-scroll" ref={sc} onScroll={e=>{const s=e.currentTarget;setFar(s.scrollHeight-s.scrollTop-s.clientHeight>400);}}><div className="u-transcript">
        {msgs.map((m,i)=><Msg key={i} m={m} c={c} mi={i} isLast={i===msgs.length-1||(i===msgs.length-2&&msgs[msgs.length-1].role==='assistant')}/>)}
      </div></div>}
      {far&&!empty&&<button type="button" className="u-jump u-ix" aria-label="Jump to latest" onClick={()=>sc.current.scrollTo({top:sc.current.scrollHeight,behavior:'smooth'})}><Icon n="arrow-down" s={18}/></button>}
      <Composer c={c} gen={gen} onH={setCompH}/>
    </div>
  </div>;
}

/* ================= composer ================= */
const HERMES_CMDS=['/stop','/steer','/queue','/background','/model','/reasoning','/undo','/sessions'];
function Composer({c,gen,onH}){
  const u=useU();const [text,setText]=useState('');const [tools,setTools]=useState({web:false,research:false,agent:c.kind==='agent'});const [files,setFiles]=useState([]);const [rec,setRec]=useState(false);const [focus,setFocus]=useState(false);const [drop,setDrop]=useState(false);
  const ta=useRef();const box=useRef();const card=useRef();const sendRef=useRef();
  useEffect(()=>{const ro=new ResizeObserver(()=>box.current&&onH(box.current.offsetHeight));ro.observe(box.current);return()=>ro.disconnect();},[]);
  useEffect(()=>u.on('compose',d=>{setText(d.text||'');if(d.tool)setTools(t=>({...t,[d.tool]:true}));setTimeout(()=>{const e=ta.current;if(e){e.focus();e.setSelectionRange(e.value.length,e.value.length);}},30);}),[]);
  useEffect(()=>u.on('attach',f=>setFiles(x=>[...x,f])),[]);
  useEffect(()=>{const e=ta.current;if(!e)return;e.style.height='auto';e.style.height=Math.min(200,e.scrollHeight)+'px';},[text,rec]);
  const tog=(k,e)=>{setTools(t=>{const v=!t[k];if(v)burstAt(u.root(),e.currentTarget,{n:7,spread:22,dir:-Math.PI/2,cone:1.6});return{...t,[k]:v};});};
  const send=()=>{const v=text.trim();if(!v&&!files.length)return;u.send(c.id,v||'(attachment)',{...tools,files,fromEl:card.current});setText('');setFiles([]);setTools(t=>({...t,research:false}));};
  const key=e=>{if(e.key==='Enter'&&!e.shiftKey&&(u.desktop||u.form!=='phone')){e.preventDefault();send();}};
  const hermes=c.kind==='hermes';const has=text.trim()||files.length;
  const notes=[tools.web&&u.t('web'),tools.research&&u.t('research')].filter(Boolean);
  return <div className="u-composer" ref={box} onDragOver={e=>{e.preventDefault();setDrop(true);}} onDragLeave={()=>setDrop(false)} onDrop={e=>{e.preventDefault();setDrop(false);const f=e.dataTransfer.files[0];if(f)setFiles(x=>[...x,{n:f.name,i:f.type.startsWith('image')?'image':'file-text'}]);}}>
    <div className="u-composer-in">
      {hermes&&text.startsWith('/')&&<div className="u-hint">{HERMES_CMDS.filter(x=>x.startsWith(text.split(' ')[0])).map(x=><button key={x} type="button" className="u-pill u-ix" style={{padding:'5px 10px',fontFamily:'var(--ub-font-mono)',fontSize:12}} onClick={()=>{setText(x+' ');ta.current.focus();}}>{x}</button>)}</div>}
      {files.length>0&&<div className="u-tray">{files.map((f,i)=><div key={f.n+i} className="u-t80"><Icon n={f.i||'file-text'} s={22}/><span>{f.n}</span><button type="button" className="rm u-ix" aria-label={'Remove '+f.n} onClick={()=>setFiles(files.filter((_,j)=>j!==i))}><Icon n="x" s={12}/></button></div>)}</div>}
      <div ref={card} className={'u-ccard u-open'+(focus?' focus':'')+(drop?' drop':'')}><OpenPx/>
        {rec?<VoiceRec onCancel={()=>setRec(false)} onDone={()=>{setRec(false);setText('What did we decide about the venue?');}}/>:
        <textarea ref={ta} className="u-ta" rows={1} value={text} placeholder={hermes?'Message Hermes, or type / for commands':u.t('message')} aria-label={u.t('message')} onChange={e=>{setText(e.target.value);if(e.target.value.trim().toLowerCase()==='unbound')u.egg('word');}} onKeyDown={key} onFocus={()=>setFocus(true)} onBlur={()=>setFocus(false)}></textarea>}
        <div className="u-tools">
          <Btn kind="tool" label={u.t('attach')} onClick={()=>u.sheet('addToChat')}><Icon n="paperclip|plus" s={18}/></Btn>
          {!hermes&&<Frag>
          <Btn kind="tool" label={u.t('web')} active={tools.web} onClick={e=>tog('web',e)}><Icon n="globe" s={18}/></Btn>
          <Btn kind="tool" label={u.t('research')} active={tools.research} onClick={e=>tog('research',e)}><Icon n="telescope" s={18}/></Btn>
          <Btn kind="tool" label={u.t('agent')} active={tools.agent} onClick={e=>tog('agent',e)}><Icon n="bot" s={18}/></Btn></Frag>}
          <span className="u-sp">{tools.agent?<button type="button" className="u-autochip u-ix" onClick={()=>u.sheet('agentAutonomy')}><Icon n="shield-check" s={13}/>{u.prefs.autonomy||'Ask before sending'}<Icon n="chevron-down" s={12}/></button>:notes.length>0&&<span key={notes.join()} className="u-toolnote">{notes.join(' · ')}</span>}</span>
          <div className="u-sendslot">{gen?<button key="s" ref={sendRef} type="button" className="u-send stop u-ix u-swap" aria-label={u.t('stop')} onClick={()=>u.stop(c.id)}><Icon n="square" s={14} fill="currentColor"/></button>:has?<button key="g" ref={sendRef} type="button" className="u-send u-ix u-swap" aria-label={u.t('send')} onClick={send}><Icon n="arrow-up" s={18} sw={2}/></button>:<button key="m" type="button" className={'u-send mic u-ix u-swap'} aria-label={u.t('voice')} onClick={()=>setRec(true)}><Icon n="mic" s={18}/></button>}</div>
        </div>
      </div>
    </div>
  </div>;
}
function VoiceRec({onCancel,onDone}){const [bars,setBars]=useState(()=>Array(48).fill(3));const [s,setS]=useState(0);
  useEffect(()=>{let t=0;const iv=setInterval(()=>{t++;setBars(b=>[...b.slice(1),4+Math.abs(Math.sin(t*.5))*14*Math.random()+Math.random()*8]);if(t%10===0)setS(x=>x+1);},100);return()=>clearInterval(iv);},[]);
  return <div className="u-rec" role="status" aria-label="Recording"><button type="button" className="u-tool u-ix" aria-label="Cancel recording" onClick={onCancel} style={{margin:0}}><Icon n="x" s={18}/></button><span className="t"><i></i>{`0:${String(s).padStart(2,'0')}`}</span><div className="u-wave">{bars.map((h,i)=><i key={i} style={{height:h,opacity:.35+i/48*.65}}></i>)}</div><button type="button" className="u-send u-ix" aria-label="Finish and transcribe" onClick={onDone}><Icon n="check" s={18} sw={2}/></button></div>;}

UB_SCREENS.list={title:'Conversations list',group:'Core',render:()=><MobileList/>};
Object.assign(window,{Inl,ConvRow,convMenuItems,Filters,ConvRows,MobileList,Sidebar,ChatView,ChatHeader,Composer,EmptyChat,Msg,convTile});

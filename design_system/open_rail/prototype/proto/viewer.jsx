// SPDX-License-Identifier: MIT
const DEVICES={phone:{l:'Phone',i:'smartphone',form:'phone',plats:['android','ios']},fold:{l:'Foldable',i:'tablet-smartphone|smartphone',form:'fold',plats:['android']},tablet:{l:'Tablet',i:'tablet',form:'tablet',plats:['android','ios']},desktop:{l:'Desktop',i:'monitor',form:'desktop',plats:['windows','macos','linux']},half:{l:'Half screen',i:'panel-left|columns-2',form:'desktop',plats:['windows','macos','linux']}};
function devSize(v){const d=v.device;if(d==='phone')return v.platform==='ios'?[393,852]:[412,892];if(d==='fold')return v.fold?[884,1104]:[344,882];if(d==='tablet')return v.rot?[820,1180]:[1180,820];if(d==='desktop')return[v.dw||1440,900];return[v.hw||720,900];}
const PLAT_L={android:'Android',ios:'iOS',windows:'Windows',macos:'macOS',linux:'Linux'};
const V0={device:'phone',theme:'dark',accent:'deep-navy',platform:'android',lang:'en',reduced:false,split:false,fold:true,rot:false,drawer:null};
const INVENTORY=[
['Core',['Onboarding (4 pages)','onboarding'],['Conversations list · mobile','list'],['Sidebar · desktop / tablet','home'],['Search','search'],['Search palette ⌘K','@searchPalette'],['Model picker','models'],['Model picker dialog','@modelsDialog']],
['Chat states',['Empty chat · greeting','#empty'],['No model selected','#nomodel'],['Reasoning','#prime'],['Attachments','#q3'],['Code block + revisions','#pager'],['Web search + citations','#ferry'],['Image generation','#light'],['Agent run + approval','#agent'],['Hermes chat','#hermes'],['Error + cancelled message','#contract'],['Live send + streaming','!send']],
['Chat sheets & dialogs',['Add to chat','@addToChat'],['Rename chat','@rename'],['Conversation menu','@menu'],['Move to folder','@moveFolder'],['Project picker','@projectPicker'],['Export','@export'],['Technical info','@techInfo'],['Message info','@msgInfo'],['Share','@share'],['Report','@report'],['Compare revisions','@revisionCompare'],['Full-screen image','@imageView'],['Image gallery','gallery'],['Web search settings','@webSearchSettings'],['Missing attachment recovery','@missingAttachment'],['API key required','@apiKeyRequired']],
['Agent',['Agent autonomy','@agentAutonomy'],['Agent chat settings','@agentChatSettings'],['Agent run detail','@agentRunDetail'],['Agent run history','@agentRunHistory'],['Run resources','@agentRunResource'],['Workspace files','@agentWorkspaceFiles'],['Artifact browser','@agentArtifacts'],['Artifact preview','@artifactPreview'],['Recipe picker','@recipePicker'],['Recipe editor','@recipeEditor']],
['Hermes',['Hermes management','hermes'],['Hermes dialogs','@hermesDialogs'],['Hermes commands','@hermesHelp']],
['Settings',['Settings hub','settings'],['Advanced settings','advanced'],['Theme','@theme'],['Accent color','@accent'],['Language','@language'],['Search settings','@settingsSearch']],
['Account',['Sign-in method','authMethod'],['Email sign-in','emailAuth'],['Anonymous account','anonAccount'],['Recovery phrase entry','recoveryEntry'],['Recovery phrase confirm','@recoveryConfirm'],['Anonymous email','@anonEmail'],['Subscription','subscription'],['Upgrade prompt','@upgrade'],['Subscription key required','@subKeyRequired'],['Devices','devices'],['Tip jar','@tipJar']],
['AI & keys',['API key setup','apiKey'],['ChatGPT subscription','chatgptSub'],['Self-hosted endpoints','selfHosted'],['Edit endpoint','editEndpoint'],['Helper models','helperModels'],['Helper model picker','@helperPicker'],['Model settings','@modelSettings']],
['Chat settings',['Assistant hub','assistantHub'],['System prompt editor','@promptEditor'],['Agentic chats','agentSettings'],['Folders','folders'],['Folder contents','folderContents'],['Folder editor','@folderEditor'],['Projects','projects'],['Project editor','@projectEditor'],['Project files','@projectFiles'],['SSH targets','ssh'],['MCP servers','mcp'],['Google connector','googleConnector']],
['Data & security',['Sync settings','sync'],['Sync passphrase','@syncPassphrase'],['Initial sync choice','@initialSync'],['Sync conflicts','syncConflicts'],['Security key','@securityKey'],['Backup & restore','backup'],['Backup progress','@backupProgress'],['Restore','restore'],['Usage statistics','stats'],['Budget','@budget'],['Log settings','logs'],['Design token gallery','tokens'],['App lock','appLock'],['Lock screen','lock']],
['About & danger',['Contact developer','@contact'],['Check for updates','@update'],['Delete all conversations','@deleteAll'],['Delete account','@deleteAccount']]
];
const MOTION=[
{n:'Logo intro',d:'The rail draws itself (1s, ease-out), then pixels escape from the openings (550ms spring, 38ms stagger).',t:'duration-deliberate · ease-spring',a:{type:'fx',name:'logo'}},
{n:'Logo scatter',d:'Long-press any logo. Pixels fly apart and spring back after 1.5s.',t:'1000ms · ease-spring',a:{type:'fx',name:'scatter'}},
{n:'Send trail',d:'A stream of accent pixels leaves the bubble and lands on the reply, then the pixel-hop wait indicator runs.',t:'620ms + 24ms stagger',a:{type:'fx',name:'send'}},
{n:'Token stream',d:'Words fade in from accent ink with a 3px blur. A pixel cursor sheds sparks while streaming.',t:'450ms ease-out',a:{type:'fx',name:'send'}},
{n:'Reasoning fold',d:'Live seconds counter while thinking, then it folds away. Height animates on grid rows.',t:'duration-slow',a:{type:'conv',id:'prime'}},
{n:'Open corner',d:'Key surfaces leave the top-right corner open, like the logo. On focus the gap widens and its pixels light up.',t:'duration-slow · ease-out',a:{type:'conv',id:'q3'}},
{n:'Rail indicator',d:'Selection rails grow from the center with a spring, and one pixel sparks off the top.',t:'duration-slow · ease-spring',a:{type:'screen',id:'home'}},
{n:'Pixel shimmer',d:'Primary CTAs sweep a checker of light across on hover and on press.',t:'1200ms ease-in-out',a:{type:'screen',id:'onboarding'}},
{n:'Accent wave',d:'Changing theme or accent reveals the new palette in a circle from your tap.',t:'700ms ease-out (View Transitions)',a:{type:'overlay',id:'accent'}},
{n:'Sheet rise and drag',d:'Sheets rise on ease-out. Drag the handle down to dismiss, with velocity detection.',t:'duration-slow / duration-med',a:{type:'overlay',id:'addToChat'}},
{n:'Dialog',d:'Fade plus scale from 0.96. The icon circle pops with a spring.',t:'duration-med · ease-out',a:{type:'overlay',id:'rename'}},
{n:'Menu',d:'Scale from 0.94 at the anchor corner, items stagger in at 18ms.',t:'duration-med',a:{type:'overlay',id:'menu'}},
{n:'List stagger',d:'Rows slide 6px and fade, 24ms apart, on first view only.',t:'duration-stagger',a:{type:'screen',id:'models'}},
{n:'Page push',d:'Mobile pushes slide 28px and fade. Desktop changes are near-instant (120ms fade).',t:'duration-slow',a:{type:'screen',id:'settings'}},
{n:'Model pill morph',d:'Choosing a model trails pixels from the row into the pill, which wipes in the new name.',t:'480ms',a:{type:'screen',id:'models'}},
{n:'Swipe row',d:'On phones, swipe right to favorite and left to delete. It springs back when released.',t:'duration-slow · ease-spring',a:{type:'screen',id:'list'}},
{n:'Send slot morph',d:'Mic, send and stop swap with a spring rotation. Stop shows a spinning progress ring.',t:'duration-med',a:{type:'fx',name:'send'}},
{n:'Image arrival',d:'Generated images resolve through a random pixel dissolve.',t:'1600ms',a:{type:'conv',id:'light'}},
{n:'Snackbar',d:'Springs up 16px, leaves on ease-in-out. Info and success last 2s, warnings 4s.',t:'duration-slow',a:{type:'toast'}},
{n:'Ambient field',d:'Settings, onboarding and empty chat drift faint accent pixels out of the top-right corner. They follow the pointer slightly. Static under reduced motion.',t:'continuous',a:{type:'conv',state:'empty'}}
];
const EGGS=[{id:'logo',n:'Escape hatch',h:'Long-press any logo.'},{id:'word',n:'Unbound',h:'Type the word “unbound” into the composer or search.'},{id:'version',n:'Developer mode',h:'Tap Version in Settings › About seven times. It really unlocks the token gallery.'},{id:'pull',n:'Overscroll',h:'Keep pulling down at the top of the conversation list.'},{id:'konami',n:'Prism',h:'↑ ↑ ↓ ↓ ← → ← → B A on a keyboard.'},{id:'night',n:'Night owl',h:'Open an empty chat between midnight and 5 a.m.'},{id:'hop',n:'Hop',h:'Click a logo once and its pixels hop. Double-click replays the intro.'}];

function Viewer(){
  const [v,setV]=useState(()=>{try{return{...V0,...JSON.parse(localStorage.getItem('ubv1')||'{}'),drawer:null};}catch(e){return V0;}});
  const [found,setFound]=useState(()=>{try{return JSON.parse(localStorage.getItem('ubv1eggs')||'[]');}catch(e){return[];}});
  const [reveal,setReveal]=useState({});const [q,setQ]=useState('');
  const stage=useRef();const [sz,setSz]=useState({w:1200,h:800});
  useEffect(()=>{const{drawer,...rest}=v;localStorage.setItem('ubv1',JSON.stringify(rest));},[v]);
  useEffect(()=>{const h=e=>setFound(f=>{if(f.includes(e.detail))return f;const n=[...f,e.detail];localStorage.setItem('ubv1eggs',JSON.stringify(n));return n;});window.addEventListener('ub-egg',h);return()=>window.removeEventListener('ub-egg',h);},[]);
  useEffect(()=>{const ro=new ResizeObserver(([e])=>setSz({w:e.contentRect.width,h:e.contentRect.height}));ro.observe(stage.current);return()=>ro.disconnect();},[]);
  const set=(p,ev)=>{const apply=()=>ReactDOM.flushSync(()=>setV(x=>({...x,...p})));if(ev&&ev.clientX!=null&&document.startViewTransition&&!v.reduced&&!matchMedia('(prefers-reduced-motion: reduce)').matches&&('theme' in p||'accent' in p)){document.documentElement.style.setProperty('--vtx',ev.clientX+'px');document.documentElement.style.setProperty('--vty',ev.clientY+'px');document.startViewTransition(apply);}else apply();};
  const setDevice=d=>{const D=DEVICES[d];set({device:d,platform:D.plats.includes(v.platform)?v.platform:D.plats[0]});};
  const [w,h]=devSize(v);const D=DEVICES[v.device];const form=v.device==='fold'&&!v.fold?'phone':D.form;
  const bezel=form!=='desktop'?(form==='phone'?12:14):0;const chromeW=w+bezel*2,chromeH=h+bezel*2;
  const frames=v.split?[{theme:'light'},{theme:'dark'}]:[{theme:v.theme}];
  const availW=(sz.w-48-(frames.length-1)*32)/frames.length,availH=sz.h-60;const sc=Math.min(1,availW/chromeW,availH/chromeH);
  const cmd=d=>window.dispatchEvent(new CustomEvent('ub-cmd',{detail:d}));
  const jump=id=>{if(id[0]==='#'){const x=id.slice(1);cmd(x==='empty'||x==='nomodel'?{type:'conv',state:x}:{type:'conv',id:x});}else if(id[0]==='@')cmd({type:'overlay',id:id.slice(1)});else if(id[0]==='!')cmd({type:'fx',name:id.slice(1)});else cmd({type:'screen',id});if(sz.w<900)set({drawer:null});};
  const drag=useRef(null);
  const dd=e=>{drag.current={x:e.clientX,w};e.currentTarget.setPointerCapture(e.pointerId);};
  const dm=e=>{if(!drag.current)return;const nw=Math.round(Math.max(v.device==='half'?480:640,Math.min(2200,drag.current.w+(e.clientX-drag.current.x)*2/sc)));set(v.device==='half'?{hw:nw}:v.device==='desktop'?{dw:nw}:{});};
  const du=()=>{drag.current=null;};
  const status=id=>{if(id[0]==='#'||id[0]==='!')return'done';if(id[0]==='@'){const O=UB_OVERLAYS[id.slice(1)];return O&&!O.stub?'done':'next';}const S=UB_SCREENS[id];return id==='home'||(S&&!S.stub)?'done':'next';};
  const total=INVENTORY.reduce((a,g)=>a+g.length-1,0);const done=INVENTORY.reduce((a,g)=>a+g.slice(1).filter(x=>status(x[1])==='done').length,0);
  return <div className="v-root" data-theme="dark" data-accent={v.accent}>
    <header className="v-bar">
      <div className="v-brand"><span className="ub-logo" style={{width:26}}></span><b>UnboundChat</b><span className="v-dim">Open Rail redesign</span></div>
      <div className="v-seg" role="radiogroup" aria-label="Device">{Object.entries(DEVICES).map(([k,d])=><button key={k} type="button" role="radio" aria-checked={v.device===k} className={v.device===k?'on':''} onClick={()=>setDevice(k)} title={d.l}><Icon n={d.i} s={16}/><span>{d.l}</span></button>)}</div>
      <div className="v-tools">
        {v.device==='fold'&&<button type="button" className="v-btn" onClick={()=>set({fold:!v.fold})}><Icon n={v.fold?'fold-horizontal|minimize-2':'unfold-horizontal|maximize-2'} s={16}/>{v.fold?'Fold':'Unfold'}</button>}
        {v.device==='tablet'&&<button type="button" className="v-btn" onClick={()=>set({rot:!v.rot})}><Icon n="rotate-cw" s={16}/>Rotate</button>}
        <select className="v-sel" value={v.platform} onChange={e=>set({platform:e.target.value})} aria-label="Platform">{D.plats.map(p=><option key={p} value={p}>{PLAT_L[p]}</option>)}</select>
        <select className="v-sel" value={v.lang} onChange={e=>set({lang:e.target.value})} aria-label="Language">{LANGS.map(l=><option key={l.id} value={l.id}>{l.native}</option>)}</select>
        <div className="v-acc" role="radiogroup" aria-label="Accent">{ACCENTS.map(([id,n,c])=><button key={id} type="button" role="radio" aria-checked={v.accent===id} title={n} className={v.accent===id?'on':''} style={{'--c':c}} onClick={e=>set({accent:id},e)}></button>)}</div>
        <button type="button" className={'v-btn icon'+(v.split?' on':'')} onClick={()=>set({split:!v.split})} title="Light and dark side by side" aria-pressed={v.split}><Icon n="columns-2|columns" s={16}/></button>
        {!v.split&&<button type="button" className="v-btn icon" onClick={e=>set({theme:v.theme==='dark'?'light':'dark'},e)} title="Toggle theme" aria-label="Toggle theme"><Icon n={v.theme==='dark'?'moon':'sun'} s={16}/></button>}
        <button type="button" className={'v-btn icon'+(v.reduced?' on':'')} onClick={()=>set({reduced:!v.reduced})} title="Reduced motion" aria-pressed={v.reduced}><Icon n="accessibility|person-standing" s={16}/></button>
        <span className="v-div"></span>
        {[['screens','layout-list|list','Screens'],['motion','wand-sparkles|wand-2','Motion'],['eggs','egg','Eggs']].map(([k,i,l])=><button key={k} type="button" className={'v-btn'+(v.drawer===k?' on':'')} onClick={()=>set({drawer:v.drawer===k?null:k})}><Icon n={i} s={16}/>{l}{k==='eggs'&&<span className="v-count">{found.length}/{EGGS.length}</span>}</button>)}
      </div>
    </header>
    <main className="v-stage" ref={stage}>
      <div className="v-frames">{frames.map((f,i)=><div key={i} className="v-fwrap" style={{width:chromeW*sc,height:chromeH*sc}}>
        <div className={'v-frame '+form+(v.platform==='ios'?' ios':'')} style={{width:chromeW,height:chromeH,padding:bezel,transform:`scale(${sc})`}}>
          <div className="v-screen" style={{width:w,height:h}}><UBApp cfg={{...v,theme:f.theme,form,w,h}} setCfg={set} primary={i===0}/></div>
          {(v.device==='desktop'||v.device==='half')&&i===frames.length-1&&<div className="v-handle" onPointerDown={dd} onPointerMove={dm} onPointerUp={du} onDoubleClick={()=>set(v.device==='half'?{hw:720}:{dw:1440})} title="Drag to resize · double-click to reset"><i></i></div>}
        </div>
        <div className="v-cap">{D.l}{v.device==='fold'?(v.fold?' · open':' · closed'):''} · {PLAT_L[v.platform]} · {w}×{h}{v.split?' · '+f.theme:''}{sc<1?` · ${Math.round(sc*100)}%`:''}</div>
      </div>)}</div>
    </main>
    {v.drawer&&<aside className="v-drawer" aria-label={v.drawer}>
      <div className="v-dh"><b>{v.drawer==='screens'?'Every screen':v.drawer==='motion'?'Motion lab':'Easter eggs'}</b><span className="v-dim">{v.drawer==='screens'?`${done} of ${total} designed`:v.drawer==='motion'?'Plays in the frame':`${found.length} of ${EGGS.length} found`}</span><span className="u-sp"></span><button type="button" className="v-btn icon" aria-label="Close" onClick={()=>set({drawer:null})}><Icon n="x" s={16}/></button></div>
      {v.drawer==='screens'&&<Frag><div className="v-prog"><i style={{width:(done/total*100)+'%'}}></i></div><input className="v-search" placeholder="Filter screens" value={q} onChange={e=>setQ(e.target.value)}/><div className="v-list">{INVENTORY.map(([g,...items])=>{const it=items.filter(x=>!q||x[0].toLowerCase().includes(q.toLowerCase()));if(!it.length)return null;return <div key={g}><div className="v-gh">{g}</div>{it.map(([l,id])=>{const s=status(id);return <button key={l} type="button" className={'v-item '+s} onClick={()=>jump(id)}><i></i><span>{l}</span>{s==='next'&&<em>next round</em>}</button>;})}</div>;})}</div></Frag>}
      {v.drawer==='motion'&&<div className="v-list">{MOTION.map(m=><div key={m.n} className="v-mo"><div style={{display:'flex',alignItems:'center',gap:8}}><b>{m.n}</b><span className="u-sp"></span><button type="button" className="v-btn sm" onClick={()=>cmd(m.a)}><Icon n="play" s={12}/>Play</button></div><p>{m.d}</p><code>{m.t}</code></div>)}</div>}
      {v.drawer==='eggs'&&<div className="v-list">{EGGS.map(e=>{const f=found.includes(e.id);return <div key={e.id} className={'v-mo'+(f?' found':'')}><div style={{display:'flex',alignItems:'center',gap:8}}><Icon n={f?'circle-check|check':'egg'} s={16}/><b>{f||reveal[e.id]?e.n:'???'}</b><span className="u-sp"></span>{!f&&!reveal[e.id]&&<button type="button" className="v-btn sm" onClick={()=>setReveal(r=>({...r,[e.id]:1}))}>Hint</button>}{(f||reveal[e.id])&&e.id!=='night'&&<button type="button" className="v-btn sm" onClick={()=>cmd(e.id==='logo'||e.id==='hop'?{type:'fx',name:'scatter'}:{type:'fx',name:'egg',egg:e.id})}><Icon n="play" s={12}/>Trigger</button>}</div>{(f||reveal[e.id])&&<p>{e.h}</p>}</div>;})}<p className="v-dim" style={{padding:'8px 4px',fontSize:12,lineHeight:1.5}}>Every egg is decorative, skips under reduced motion, and never blocks input.</p></div>}
    </aside>}
  </div>;
}
ReactDOM.createRoot(document.getElementById('root')).render(<Viewer/>);

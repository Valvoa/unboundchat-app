// SPDX-License-Identifier: MIT
const {useState,useEffect,useRef,useMemo,useCallback,useContext,createContext,useLayoutEffect,Fragment}=React;
const UCtx=createContext(null);
const useU=()=>useContext(UCtx);
window.UB_SCREENS=window.UB_SCREENS||{};
window.UB_OVERLAYS=window.UB_OVERLAYS||{};

/* ---------- i18n ---------- */
const I18N={
en:{newChat:'New chat',search:'Search',allChats:'All chats',favorites:'Favorites',recent:'Recent',folders:'Folders',projects:'Projects',message:'Message',settings:'Settings',morning:'Good morning',afternoon:'Good afternoon',evening:'Good evening',night:'Still up',greetSub:'Your models, your rules. What are we working on?',models:'Models',searchModels:'Search models',account:'Account',aiKeys:'AI & API keys',connectors:'Connectors',chat:'Chat',notifications:'Notifications',appearance:'Appearance',data:'Data',security:'Security & privacy',about:'About',advanced:'Advanced settings',danger:'Danger zone',attach:'Attach',web:'Web search',research:'Deep Research',agent:'Agent Mode',voice:'Voice input',send:'Send',stop:'Stop',edit:'Edit',regen:'Regenerate',read:'Read aloud',copy:'Copy',share:'Share',report:'Report',info:'Info',thinking:'Thinking',thought:'Thought for {n} seconds',searchChats:'Search chats',noResults:'No results',support:'Support',today:'Today',back:'Back',more:'More'},
ar:{newChat:'محادثة جديدة',search:'بحث',allChats:'كل المحادثات',favorites:'المفضلة',recent:'الأخيرة',folders:'المجلدات',projects:'المشاريع',message:'رسالة',settings:'الإعدادات',morning:'صباح الخير',afternoon:'طاب يومك',evening:'مساء الخير',night:'ما زلت مستيقظاً',greetSub:'نماذجك، قواعدك. على ماذا نعمل؟',models:'النماذج',searchModels:'ابحث في النماذج',account:'الحساب',aiKeys:'الذكاء الاصطناعي ومفاتيح API',connectors:'الموصلات',chat:'المحادثة',notifications:'الإشعارات',appearance:'المظهر',data:'البيانات',security:'الأمان والخصوصية',about:'حول',advanced:'إعدادات متقدمة',danger:'منطقة الخطر',attach:'إرفاق',web:'بحث الويب',research:'بحث معمّق',agent:'وضع الوكيل',voice:'إدخال صوتي',send:'إرسال',stop:'إيقاف',edit:'تعديل',regen:'إعادة التوليد',read:'قراءة بصوت عالٍ',copy:'نسخ',share:'مشاركة',report:'إبلاغ',info:'معلومات',thinking:'يفكر',thought:'فكّر لمدة {n} ثوانٍ',searchChats:'ابحث في المحادثات',noResults:'لا نتائج',support:'الدعم',today:'اليوم',back:'رجوع',more:'المزيد'},
ja:{newChat:'新しいチャット',search:'検索',allChats:'すべてのチャット',favorites:'お気に入り',recent:'最近',folders:'フォルダ',projects:'プロジェクト',message:'メッセージ',settings:'設定',morning:'おはようございます',afternoon:'こんにちは',evening:'こんばんは',night:'まだ起きてる',greetSub:'あなたのモデル、あなたのルール。何に取り組みますか？',models:'モデル',searchModels:'モデルを検索',account:'アカウント',aiKeys:'AIとAPIキー',connectors:'コネクタ',chat:'チャット',notifications:'通知',appearance:'外観',data:'データ',security:'セキュリティとプライバシー',about:'このアプリについて',advanced:'詳細設定',danger:'危険ゾーン',attach:'添付',web:'ウェブ検索',research:'ディープリサーチ',agent:'エージェントモード',voice:'音声入力',send:'送信',stop:'停止',edit:'編集',regen:'再生成',read:'読み上げ',copy:'コピー',share:'共有',report:'報告',info:'情報',thinking:'思考中',thought:'{n}秒間思考しました',searchChats:'チャットを検索',noResults:'結果なし',support:'サポート',today:'今日',back:'戻る',more:'その他'},
th:{newChat:'แชทใหม่',search:'ค้นหา',allChats:'แชททั้งหมด',favorites:'รายการโปรด',recent:'ล่าสุด',folders:'โฟลเดอร์',projects:'โปรเจกต์',message:'ข้อความ',settings:'การตั้งค่า',morning:'อรุณสวัสดิ์',afternoon:'สวัสดีตอนบ่าย',evening:'สวัสดีตอนเย็น',night:'ยังไม่นอนอีกเหรอ',greetSub:'โมเดลของคุณ กฎของคุณ วันนี้จะทำอะไรดี?',models:'โมเดล',searchModels:'ค้นหาโมเดล',account:'บัญชี',aiKeys:'AI และคีย์ API',connectors:'ตัวเชื่อมต่อ',chat:'แชท',notifications:'การแจ้งเตือน',appearance:'รูปลักษณ์',data:'ข้อมูล',security:'ความปลอดภัยและความเป็นส่วนตัว',about:'เกี่ยวกับ',advanced:'การตั้งค่าขั้นสูง',danger:'โซนอันตราย',attach:'แนบ',web:'ค้นเว็บ',research:'ค้นคว้าเชิงลึก',agent:'โหมดเอเจนต์',voice:'ป้อนด้วยเสียง',send:'ส่ง',stop:'หยุด',edit:'แก้ไข',regen:'สร้างใหม่',read:'อ่านออกเสียง',copy:'คัดลอก',share:'แชร์',report:'รายงาน',info:'ข้อมูล',thinking:'กำลังคิด',thought:'คิดเป็นเวลา {n} วินาที',searchChats:'ค้นหาแชท',noResults:'ไม่พบผลลัพธ์',support:'สนับสนุน',today:'วันนี้',back:'กลับ',more:'เพิ่มเติม'},
hu:{newChat:'Új csevegés',search:'Keresés',allChats:'Összes csevegés',favorites:'Kedvencek',recent:'Legutóbbi',folders:'Mappák',projects:'Projektek',message:'Üzenet',settings:'Beállítások',morning:'Jó reggelt',afternoon:'Jó napot',evening:'Jó estét',night:'Még ébren vagy',greetSub:'A te modelljeid, a te szabályaid. Min dolgozunk?',models:'Modellek',searchModels:'Modellek keresése',account:'Fiók',aiKeys:'MI és API-kulcsok',connectors:'Csatlakozók',chat:'Csevegés',notifications:'Értesítések',appearance:'Megjelenés',data:'Adatok',security:'Biztonság és adatvédelem',about:'Névjegy',advanced:'Speciális beállítások',danger:'Veszélyzóna',attach:'Csatolás',web:'Webes keresés',research:'Mélykutatás',agent:'Ügynök mód',voice:'Hangbevitel',send:'Küldés',stop:'Leállítás',edit:'Szerkesztés',regen:'Újragenerálás',read:'Felolvasás',copy:'Másolás',share:'Megosztás',report:'Jelentés',info:'Infó',thinking:'Gondolkodik',thought:'{n} másodpercig gondolkodott',searchChats:'Csevegések keresése',noResults:'Nincs találat',support:'Támogatás',today:'Ma',back:'Vissza',more:'Továbbiak'}
};
const LANGS=[{id:'en',name:'English',native:'English'},{id:'ar',name:'Arabic',native:'العربية',rtl:true},{id:'ja',name:'Japanese',native:'日本語'},{id:'th',name:'Thai',native:'ไทย'},{id:'hu',name:'Hungarian',native:'Magyar'}];
function tr(lang,k,v){let s=(I18N[lang]&&I18N[lang][k])||I18N.en[k]||k;if(v)for(const x in v)s=s.replace('{'+x+'}',v[x]);return s;}

/* ---------- icons (Lucide) ---------- */
const _pas=s=>s.replace(/(^|-)([a-z0-9])/g,(m,a,b)=>b.toUpperCase());
const _ic={};
function icoNode(n){if(_ic[n]!==undefined)return _ic[n];const L=window.lucide&&window.lucide.icons;let r=null;if(L){for(const k of n.split('|')){const v=L[_pas(k)];if(v){r=typeof v[0]==='string'?v[2]:v;break;}}}return _ic[n]=r;}
function Icon({n,s=18,sw=1.6,className,style,fill}){const kids=icoNode(n)||[];return <svg className={className} style={style} width={s} height={s} viewBox="0 0 24 24" fill={fill||'none'} stroke="currentColor" strokeWidth={sw} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">{kids.map(([t,a],i)=>React.createElement(t,{...a,key:i}))}</svg>;}

/* ---------- fx ---------- */
function relRect(root,el){const r=root.getBoundingClientRect(),e=el.getBoundingClientRect(),k=(r.width/root.offsetWidth)||1;return{x:(e.left-r.left)/k,y:(e.top-r.top)/k,w:e.width/k,h:e.height/k};}
function fxLayer(root){return root&&root.querySelector(':scope > .u-fx');}
function isReduced(root){return !root||root.hasAttribute('data-reduced')||matchMedia('(prefers-reduced-motion: reduce)').matches;}
function burst(root,x,y,o={}){if(isReduced(root))return;const L=fxLayer(root);if(!L)return;const n=o.n||10,sp=o.spread||36;for(let i=0;i<n;i++){const d=document.createElement('i');const mn=o.min||2,mx=o.max||5;const s=mn+Math.random()*(mx-mn);d.className='u-fxpx';d.style.cssText=`left:${x}px;top:${y}px;width:${s}px;height:${s}px;background:${o.color||'var(--ub-accent)'}`;L.appendChild(d);const a=o.dir!=null?o.dir+(Math.random()-.5)*(o.cone||1.4):Math.random()*Math.PI*2;const dist=sp*(.45+Math.random()*.8);const dur=(o.dur||720)*(.7+Math.random()*.6);const an=d.animate([{transform:'translate(-50%,-50%)',opacity:1},{transform:`translate(calc(-50% + ${Math.cos(a)*dist}px),calc(-50% + ${Math.sin(a)*dist+(o.grav||0)}px)) rotate(${(Math.random()-.5)*180}deg) scale(.35)`,opacity:0}],{duration:dur,easing:'cubic-bezier(.2,.7,.2,1)',delay:o.delay?Math.random()*o.delay:0,fill:'both'});an.onfinish=()=>d.remove();}}
function burstAt(root,el,o={}){if(!root||!el)return;const r=relRect(root,el);burst(root,r.x+r.w*(o.ax!=null?o.ax:.5),r.y+r.h*(o.ay!=null?o.ay:.5),o);}
function trail(root,a,b,o={}){if(isReduced(root)||!a||!b)return;const L=fxLayer(root);if(!L)return;const RR=el=>el.getBoundingClientRect?relRect(root,el):el;const A=RR(a),B=RR(b);const x0=A.x+A.w*(o.ax!=null?o.ax:.9),y0=A.y+A.h*(o.ay!=null?o.ay:.1),x1=B.x+B.w*(o.bx!=null?o.bx:.1),y1=B.y+B.h*(o.by!=null?o.by:.5);const n=o.n||14;for(let i=0;i<n;i++){const d=document.createElement('i');const s=2+Math.random()*4;d.className='u-fxpx';d.style.cssText=`left:0;top:0;width:${s}px;height:${s}px;background:${o.color||'var(--ub-accent)'}`;L.appendChild(d);const cx=(x0+x1)/2+(Math.random()-.5)*80+(o.bend||0),cy=Math.min(y0,y1)-40-Math.random()*60;const fr=[];for(let k=0;k<=8;k++){const t=k/8,u=1-t;const x=u*u*x0+2*u*t*cx+t*t*x1+(Math.random()-.5)*6,y=u*u*y0+2*u*t*cy+t*t*y1+(Math.random()-.5)*6;fr.push({transform:`translate(${x}px,${y}px) rotate(${k*20}deg) scale(${1-t*.5})`,opacity:k===8?0:1});}const an=d.animate(fr,{duration:(o.dur||620)+Math.random()*180,delay:i*(o.gap||24),easing:'cubic-bezier(.4,0,.2,1)',fill:'both'});an.onfinish=()=>d.remove();}}
function rain(root,o={}){if(isReduced(root))return;const W=root.offsetWidth,H=root.offsetHeight;for(let i=0;i<(o.n||60);i++){setTimeout(()=>burst(root,Math.random()*W,H*(.2+Math.random()*.8),{n:1,spread:H*.5,dir:-Math.PI/4,cone:.6,min:3,max:8,dur:1800,color:o.color}),Math.random()*900);}}

/* ---------- logo (the real Open mark, inlined so its pixels can move) ---------- */
const LG_RAIL="M 489 331 H 320 C 273 331 239 368 239 418 V 637 C 239 688 275 724 322 724 H 344 V 811 C 344 829 362 838 376 826 L 474 724 H 659 C 708 724 739 690 739 642 V 553";
const LG_PX0=[[577,403,85,86,11,0],[676,316,66,69,8,0],[673,218,41,43,4,0],[582,310,32,33,3,0],[781,283,29,29,3,0],[803,182,22,24,2,0],[560,269,14,15,1,0],[534,301,13,13,1,0],[513,331,12,12,1,0],[593,219,10,10,1,0],[765,234,9,9,1,0],[852,355,8,8,1,0],[479,313,21,22,1,0],[488,302,22,22,1,0],[500,320,14,14,1,0],[514,331,11,12,1,0],[717,527,12,12,1,0],[727,536,18,18,1,0],[741,542,14,14,1,0],[727,436,33,34,3,1],[799,386,18,18,2,1],[751,500,12,12,1,1],[737,516,10,9,1,1],[769,482,3,3,.7,2]];
const LG_PX=LG_PX0.map(p=>{const cx=p[0]+p[2]/2,cy=p[1]+p[3]/2;return[...p,Math.min(Math.hypot(cx-489,cy-331),Math.hypot(cx-739,cy-553))];}).sort((a,b)=>a[6]-b[6]);
let _lgN=0;
function Logo({size=48,intro=false,alive=false,egg=false,className='',style,label='UnboundChat'}){
  const id=useMemo(()=>'lg'+(++_lgN),[]);const u=useU();const ref=useRef();
  const [sc,setSc]=useState(null);const [play,setPlay]=useState(intro);const [k,setK]=useState(0);const [hop,setHop]=useState(false);
  const tm=useRef();
  const scatter=()=>{setSc(LG_PX.map(()=>[(Math.random()-.5)*900,(Math.random()-.5)*900,(Math.random()-.5)*220]));if(u){burstAt(u.root(),ref.current,{n:22,spread:size*1.4,max:6});}setTimeout(()=>setSc(null),1500);u&&u.egg&&u.egg('logo');};
  useEffect(()=>{if(!u)return;return u.on('logo-replay',()=>{setPlay(true);setK(x=>x+1);});},[u]);
  useEffect(()=>{if(!u||!egg)return;return u.on('logo-scatter',scatter);},[u,egg]);
  const down=e=>{if(!egg)return;tm.current=setTimeout(scatter,600);};
  const up=()=>clearTimeout(tm.current);
  const click=()=>{if(!egg)return;setHop(true);u&&u.egg&&u.egg('hop');setTimeout(()=>setHop(false),700);};
  const dbl=()=>{if(!egg)return;setPlay(true);setK(x=>x+1);};
  const r=`#${id}r`;
  return <svg key={k} ref={ref} className={`u-logo${play?' intro':''}${alive?' alive':''}${sc?' sc':''}${hop?' hop':''} ${className}`} style={style} width={size} height={size} viewBox="0 0 1024 1024" role="img" aria-label={label} onPointerDown={down} onPointerUp={up} onPointerLeave={up} onClick={click} onDoubleClick={dbl} onContextMenu={e=>egg&&e.preventDefault()}>
    <defs>
      <linearGradient id={id+'a'} x1="236" y1="818" x2="760" y2="304" gradientUnits="userSpaceOnUse"><stop offset="0" stopColor="#74efff"/><stop offset=".46" stopColor="#9cffff"/><stop offset="1" stopColor="#54dfff"/></linearGradient>
      <linearGradient id={id+'b'} x1="575" y1="490" x2="828" y2="185" gradientUnits="userSpaceOnUse"><stop offset="0" stopColor="#87f7ff"/><stop offset=".54" stopColor="#5ce8ff"/><stop offset="1" stopColor="#9cffff"/></linearGradient>
      <linearGradient id={id+'c'} x1="735" y1="470" x2="820" y2="340" gradientUnits="userSpaceOnUse"><stop offset="0" stopColor="#33c9ef"/><stop offset="1" stopColor="#188ac4"/></linearGradient>
    </defs>
    <g transform="translate(15 -70)">
      <g className="lg-rail" fill="none" strokeLinecap="round" strokeLinejoin="round">
        {[['#118fe6',76,.06],['#1aa9f2',58,.1],['#29dfff',44,.14],['#0d67bb',34,.9],['#3ba8f3',27,1],[`url(#${id}a)`,17,1],['#d2ffff',5,.56]].map(([s,w,o],i)=><path key={i} d={LG_RAIL} pathLength="1" stroke={s} strokeWidth={w} opacity={o}/>)}
      </g>
      {LG_PX.map((p,i)=>{const [x,y,w,h,rx,t]=p;const s=sc&&sc[i];return <g key={i} className="lg-px" style={{'--i':i,transform:s?`translate(${s[0]}px,${s[1]}px) rotate(${s[2]}deg)`:undefined}}>
        {t===2?<rect x={x} y={y} width={w} height={h} rx={rx} fill="#c9ffff"/>:<g>
        <rect x={x} y={y} width={w} height={h} rx={rx} fill="#27dfff" stroke="#27dfff" strokeWidth="38" opacity=".05"/>
        <rect x={x} y={y} width={w} height={h} rx={rx} fill="#27dfff" stroke="#27dfff" strokeWidth="24" opacity=".09"/>
        <rect x={x} y={y} width={w} height={h} rx={rx} fill="#0d67bb" stroke="#0d67bb" strokeWidth="12" strokeLinejoin="round" opacity=".9"/>
        <rect x={x} y={y} width={w} height={h} rx={rx} fill={`url(#${id}${t?'c':'b'})`} stroke={t?'#7deeff':'#b9ffff'} strokeWidth="1" strokeOpacity=".42"/></g>}
      </g>;})}
    </g>
  </svg>;
}

/* ---------- ambient pixel field ---------- */
function PixelField({n=34,className='u-pfield'}){
  const ref=useRef();
  useEffect(()=>{const c=ref.current;if(!c)return;const ctx=c.getContext('2d');let W=0,H=0,raf,t=0,col='#2d5bd9',mx=.5,my=.5,tx=.5,ty=.5;const dpr=Math.min(2,window.devicePixelRatio||1);
    const root=c.closest('.u-app');const red=isReduced(root);
    const rs=()=>{W=c.clientWidth;H=c.clientHeight;c.width=W*dpr;c.height=H*dpr;ctx.setTransform(dpr,0,0,dpr,0,0);};
    const ro=new ResizeObserver(rs);ro.observe(c);rs();
    const mk=init=>{const r=Math.random();return{x:W*(.35+Math.pow(Math.random(),.6)*.7),y:H*(init?Math.pow(Math.random(),1.6)*.8:.2+Math.random()*.6),s:r<.08?7+Math.random()*4:2+Math.random()*4,vx:.05+Math.random()*.18,vy:-.05-Math.random()*.16,life:init?Math.random()*400:0,max:300+Math.random()*500,z:.3+Math.random()*.9};};
    let P=Array.from({length:n},()=>mk(true));
    const pm=e=>{const b=c.getBoundingClientRect();tx=(e.clientX-b.left)/b.width;ty=(e.clientY-b.top)/b.height;};
    const host=c.parentElement;host&&host.addEventListener('pointermove',pm);
    const draw=()=>{if(t%40===0)col=getComputedStyle(c).getPropertyValue('--ub-accent').trim()||col;t++;mx+=(tx-mx)*.04;my+=(ty-my)*.04;ctx.clearRect(0,0,W,H);ctx.fillStyle=col;
      for(const p of P){if(!red){p.x+=p.vx*p.z;p.y+=p.vy*p.z;p.life++;}const f=p.life/p.max;const a=Math.sin(Math.PI*Math.min(1,f))*.5*(p.x/W)*(1-p.y/H*.6);ctx.globalAlpha=Math.max(0,a);ctx.fillRect(p.x+(mx-.5)*14*p.z,p.y+(my-.5)*14*p.z,p.s,p.s);if(p.life>p.max||p.x>W+10||p.y<-10)Object.assign(p,mk(false));}
      ctx.globalAlpha=1;if(!red)raf=requestAnimationFrame(draw);};
    draw();return()=>{cancelAnimationFrame(raf);ro.disconnect();host&&host.removeEventListener('pointermove',pm);};
  },[n]);
  return <canvas ref={ref} className={className} aria-hidden="true"></canvas>;
}
function Atmo({field=true}){return <Frag><div className="u-atmo"></div>{field&&<PixelField/>}</Frag>;}

/* ---------- primitives ---------- */
function Frag({children}){return children===undefined?null:children;}
function Btn(props){const {kind='icon',active,label,className='',children,tip}=props;const p={};for(const k in props){if(!['kind','active','label','className','children','tip','on'].includes(k))p[k]=props[k];}return <button type="button" className={`u-ix u-${kind}${active?' on':''} ${className}`} aria-label={label} title={tip!==false?label:undefined} aria-pressed={active===undefined?undefined:!!active} {...p}>{children}</button>;}
function Toggle({on,onChange,label}){return <button type="button" role="switch" aria-checked={!!on} aria-label={label} className={'u-switch'+(on?' on':'')} onClick={e=>{e.stopPropagation();onChange&&onChange(!on);}}><i></i></button>;}
function SRow({icon,title,sub,value,onClick,toggle,onToggle,danger,chev=true,trail,badge,disabled}){
  const isT=toggle!==undefined;const act=()=>{if(disabled)return;isT?onToggle&&onToggle(!toggle):onClick&&onClick();};
  return <div role={isT?'switch':'button'} aria-checked={isT?!!toggle:undefined} tabIndex={0} aria-disabled={disabled} className={'u-srow u-ix'+(danger?' danger':'')} style={{'--press':.99}} onClick={act} onKeyDown={e=>{if(e.key==='Enter'||e.key===' '){e.preventDefault();act();}}}>
    {icon&&<span className="u-stile"><Icon n={icon} s={16}/></span>}
    <span className="u-stext"><b>{title}{badge}</b>{sub&&<small>{sub}</small>}</span>
    {value!=null&&<span className="u-sval">{value}</span>}
    {trail}
    {isT?<Toggle on={toggle} onChange={onToggle} label={title}/>:(chev&&<Icon n="chevron-right" s={14} className="u-chev"/>)}
  </div>;
}
function Card({children,style,className=''}){return <div className={'u-card '+className} style={style}>{children}</div>;}
function SecHead({children,style}){return <div className="u-sechead" style={style}>{children}</div>;}
function OpenPx(){return <span className="u-openpx" aria-hidden="true"><i></i><i></i><i></i></span>;}
const PROV={router:{l:'OR',c:'--ub-provider-router',n:'OpenRouter'},openai:{l:'OA',c:'--ub-provider-openai',n:'OpenAI'},google:{l:'G',c:'--ub-provider-google',n:'Google'},self:{l:'SH',c:'--ub-provider-self',n:'Self-hosted'},hermes:{l:'H',c:'--ub-provider-self',n:'Hermes'}};
function PTile({p='router',s=22,cost,r}){const P=PROV[p]||PROV.router;const st=cost?{width:s,height:s,borderRadius:r||10,background:`var(--ub-cost-${cost})`,color:'var(--ub-canvas)',fontSize:s*.34}:{width:s,height:s,borderRadius:r||8,background:`color-mix(in srgb,var(${P.c}) 18%,transparent)`,color:`var(${P.c})`,fontSize:s*.4};return <span className="u-ptile" style={st} aria-hidden="true">{P.l}</span>;}
function Seg({opts,value,onChange,style}){return <div className="u-seg" role="radiogroup" style={style}>{opts.map(o=><button key={o.v} type="button" role="radio" aria-checked={value===o.v} className={'u-ix'+(value===o.v?' on':'')} onClick={()=>onChange(o.v)}>{o.i&&<Icon n={o.i} s={15}/>}{o.l}</button>)}</div>;}
function SplitChars({text,base=0}){let i=base;return text.split('').map((c,k)=><span key={k} className="ch" style={{'--i':i++}}>{c}</span>);}

/* ---------- page scaffold ---------- */
function Page({title,onBack,actions,children,atmo,headExtra,footer,bodyRef,inner=true,className=''}){
  const u=useU();
  return <div className={'u-page'+(atmo?' atmo':'')+' '+className}>{atmo&&<Atmo/>}
    <header className="u-phead">{onBack!==false&&<Btn kind="icon" label={u.t('back')} onClick={onBack||u.nav.pop}><Icon n="arrow-left" s={20} className="u-flip"/></Btn>}<h1 className="ub-text-screen-title">{title}</h1><span className="u-sp"></span>{actions}</header>
    {headExtra}
    <div className="u-pbody" ref={bodyRef}>{inner?<div className="u-pinner">{children}</div>:children}</div>{footer}
  </div>;
}

/* ---------- overlays ---------- */
function useDragDismiss(close){const [dy,setDy]=useState(0);const st=useRef(null);
  const h={onPointerDown:e=>{st.current={y:e.clientY,t:Date.now()};e.currentTarget.setPointerCapture(e.pointerId);},onPointerMove:e=>{if(!st.current)return;const k=e.currentTarget.closest('.u-app');const sc=k?k.getBoundingClientRect().height/k.offsetHeight:1;setDy(Math.max(0,(e.clientY-st.current.y)/sc));},onPointerUp:e=>{if(!st.current)return;const v=dy/(Date.now()-st.current.t);st.current=null;if(dy>110||v>.8)close();setDy(0);}};
  return [dy,h];}
function Sheet({title,sub,children,close,leaving,actions,wide,headAct,icon,danger}){
  const u=useU();const [dy,h]=useDragDismiss(close);
  if(u.desktop)return <Dialog title={title} sub={sub} close={close} leaving={leaving} actions={actions} wide={wide} headAct={headAct} icon={icon} danger={danger}>{children}</Dialog>;
  return <div className={'u-ov'+(leaving?' leaving':'')}><div className="u-scrim" onClick={close}></div>
    <div className="u-sheet" role="dialog" aria-modal="true" aria-label={title} style={dy?{transform:`translateY(${dy}px)`,animation:'none'}:undefined}>
      <div className="u-grab" {...h}><i></i></div>
      {title&&<div className="u-sheet-h" {...h}><h2>{title}</h2>{headAct}</div>}
      {sub&&<p className="u-sheet-sub">{sub}</p>}
      <div className="u-sheet-b">{children}</div>
      {actions&&<div className="u-sheet-a">{actions}</div>}
    </div></div>;
}
function Dialog({title,sub,icon,danger,children,close,leaving,actions,wide,headAct,top,noHead}){
  return <div className={'u-ov'+(leaving?' leaving':'')}><div className="u-scrim" onClick={close}></div>
    <div className={'u-dialog u-open'+(wide?' wide':'')+(top?' top':'')} role="dialog" aria-modal="true" aria-label={title}><OpenPx/>
      {!noHead&&<div className="u-dialog-h">{icon&&<span className={'u-dicon'+(danger?' danger':'')}><Icon n={icon} s={26}/></span>}<div className="row"><h2>{title}</h2>{headAct}</div>{sub&&<p style={{fontSize:14,color:'var(--ub-text-secondary)',lineHeight:1.5}}>{sub}</p>}</div>}
      <div className="u-dialog-b">{children}</div>
      {actions&&<div className="u-dialog-a">{actions}</div>}
    </div></div>;
}
function Menu({items,anchor,close,leaving}){
  const u=useU();const W=u.root().offsetWidth,H=u.root().offsetHeight;const mw=u.desktop?240:220;
  let left=anchor.x+anchor.w-mw;if(u.rtl)left=anchor.x;left=Math.max(8,Math.min(left,W-mw-8));const estH=items.length*44+12;let top=anchor.y+anchor.h+4;if(top+estH>H-8)top=Math.max(8,anchor.y-estH-4);
  return <div className={'u-ov light'+(leaving?' leaving':'')} onContextMenu={e=>{e.preventDefault();close();}}><div className="u-scrim" onClick={close}></div>
    <div className="u-menu" role="menu" style={{left,top,width:mw,transformOrigin:top<anchor.y?'bottom right':'top right'}}>
      {items.map((it,i)=>it==='-'?<div key={i} className="u-mdiv"></div>:<button key={i} role="menuitem" type="button" className={'u-mi'+(it.danger?' danger':'')} style={{'--i':i}} onClick={()=>{close();it.on&&setTimeout(it.on,60);}}><Icon n={it.i} s={20}/>{it.l}{it.k&&<span className="k">{it.k}</span>}</button>)}
    </div></div>;
}
UB_OVERLAYS.menu={title:'Menu',group:'System',hidden:true,render:p=><Menu {...p}/>};

function stub(title,group,note){return{title,group,render:()=><StubPage title={title} note={note}/>};}
function StubPage({title,note}){const u=useU();return <Page title={title} atmo><div className="u-stub" style={{minHeight:420}}><Logo size={64} alive/><h2>{title}</h2><p style={{maxWidth:340,lineHeight:1.5}}>{note||'This screen is on the build plan and will be designed in the next round, in this same prototype.'}</p></div></Page>;}

Object.assign(window,{Frag,UCtx,useU,I18N,LANGS,tr,Icon,relRect,burst,burstAt,trail,rain,isReduced,Logo,PixelField,Atmo,Btn,Toggle,SRow,Card,SecHead,OpenPx,PROV,PTile,Seg,SplitChars,Page,Sheet,Dialog,Menu,stub,StubPage});

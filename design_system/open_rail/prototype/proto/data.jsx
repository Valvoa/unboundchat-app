// SPDX-License-Identifier: MIT
const UB_MODELS=[
{id:'claude-sonnet-5',name:'Claude Sonnet 5',prov:'router',ctx:'1M',cost:'high',tags:['vision','reasoning','tools'],fav:true},
{id:'claude-opus-55',name:'Claude Opus 5.5',prov:'router',ctx:'500K',cost:'premium',tags:['vision','reasoning','tools'],fav:true},
{id:'claude-haiku-5',name:'Claude Haiku 5',prov:'router',ctx:'200K',cost:'low',tags:['vision','tools']},
{id:'gpt-56-luna',name:'GPT-5.6 Luna',prov:'router',ctx:'400K',cost:'high',tags:['vision','reasoning','tools','zdr']},
{id:'gpt-56-mini',name:'GPT-5.6 Mini',prov:'router',ctx:'400K',cost:'budget',tags:['vision','tools','zdr']},
{id:'gpt-56-direct',name:'GPT-5.6',prov:'openai',ctx:'400K',cost:'high',tags:['vision','reasoning','tools']},
{id:'gemini-38-pro',name:'Gemini 3.8 Pro',prov:'router',ctx:'2M',cost:'mid',tags:['vision','reasoning','tools']},
{id:'gemini-38-flash',name:'Gemini 3.8 Flash',prov:'router',ctx:'1M',cost:'budget',tags:['vision','reasoning','tools'],fav:true},
{id:'gemini-38-flash-direct',name:'Gemini 3.8 Flash',prov:'google',ctx:'1M',cost:'budget',tags:['vision','reasoning']},
{id:'gemini-38-image',name:'Gemini 3.8 Flash Image',prov:'router',ctx:'64K',cost:'mid',tags:['vision','image']},
{id:'flux-11-pro',name:'FLUX 1.1 Pro',prov:'router',ctx:'—',cost:'mid',tags:['image']},
{id:'deepseek-v41-flash',name:'DeepSeek V4.1 Flash',prov:'router',ctx:'256K',cost:'budget',tags:['vision','reasoning','tools']},
{id:'deepseek-r3',name:'DeepSeek R3',prov:'router',ctx:'256K',cost:'low',tags:['reasoning','tools','zdr']},
{id:'deepseek-r3-free',name:'DeepSeek R3 (free)',prov:'router',ctx:'128K',cost:'free',tags:['reasoning','free']},
{id:'llama-4-maverick',name:'Llama 4 Maverick',prov:'router',ctx:'1M',cost:'budget',tags:['vision','zdr']},
{id:'llama-4-scout-free',name:'Llama 4 Scout (free)',prov:'router',ctx:'512K',cost:'free',tags:['vision','free']},
{id:'qwen-4-235b',name:'Qwen 4 235B A22B Thinking',prov:'router',ctx:'256K',cost:'low',tags:['reasoning','tools','zdr']},
{id:'mistral-large-3',name:'Mistral Large 3',prov:'router',ctx:'256K',cost:'mid',tags:['vision','tools','zdr']},
{id:'grok-5',name:'Grok 5',prov:'router',ctx:'2M',cost:'high',tags:['vision','reasoning','tools']},
{id:'kimi-k3',name:'Kimi K3 Thinking',prov:'router',ctx:'256K',cost:'low',tags:['reasoning','tools']},
{id:'glm-5',name:'GLM 5',prov:'router',ctx:'200K',cost:'low',tags:['reasoning','tools']},
{id:'nova-pro-2',name:'Nova Pro 2',prov:'router',ctx:'300K',cost:'low',tags:['vision']},
{id:'command-a2',name:'Command A2',prov:'router',ctx:'256K',cost:'mid',tags:['tools','zdr']},
{id:'new-unpriced',name:'Aurora Preview 0926',prov:'router',ctx:'128K',cost:'unknown',tags:['reasoning']},
{id:'ollama-llama33',name:'llama3.3:70b-instruct-q4_K_M',prov:'self',ctx:'128K',cost:'free',tags:['local'],host:'Ollama · studio.local'},
{id:'lmstudio-qwen3c',name:'qwen3-coder-30b-a3b',prov:'self',ctx:'256K',cost:'free',tags:['local','tools'],host:'LM Studio · 192.0.2.20'}
];
const UB_MODEL=id=>UB_MODELS.find(m=>m.id===id)||UB_MODELS[0];
const provName=m=>m.host||PROV[m.prov].n;
const UB_FOLDERS=[{id:'split',name:'Trip to Split',icon:'folder',n:4},{id:'thesis',name:'Thesis',icon:'folder',n:12},{id:'client',name:'Client work',icon:'folder',n:7}];
const UB_PROJECTS=[{id:'launch',name:'UnboundChat 1.6 launch',files:9},{id:'reno',name:'Kitchen renovation',files:4}];
const C=(id,title,prev,time,icon,hue,x={})=>({id,title,prev,time,icon,hue,...x});
const UB_CONVS0=[
C('prime','Is 1,000,003 a prime number?','Yes. No prime up to its square root divides it.','09:41','sigma',262,{kind:'reason',model:'deepseek-r3',unread:true}),
C('agent','Find a flat in Split under €900 and draft a message','gmail.send needs your approval','09:12','bot',150,{kind:'agent',model:'claude-sonnet-5',folder:'split',unread:true,fav:true}),
C('q3','Q3 report: five plain bullets for the board','Revenue grew 18% quarter on quarter, driven by…','08:30','file-text',210,{kind:'files',model:'gemini-38-pro',folder:'client'}),
C('pager','Why does the sync pager skip the last page?','The loop exits when `cursor == null`, but the server…','Yesterday','code-xml|code-2|code',30,{kind:'code',model:'claude-opus-55',project:'launch',fav:true}),
C('ferry','When does the Split–Hvar catamaran leave on Sundays?','On Sundays the first catamaran leaves at 07:45…','Yesterday','globe',190,{kind:'web',model:'gpt-56-luna',folder:'split'}),
C('hermes','Hermes · home server','Two fares tie at €18.50. Which one should I take?','Yesterday','radio-tower',40,{kind:'hermes',model:'hermes',unread:true}),
C('light','A lighthouse made of glass, at dusk','Generated image · FLUX 1.1 Pro','Mon','image',320,{kind:'image',model:'flux-11-pro'}),
C('contract','Translate the tenancy contract into German','Provider returned 429: rate limited','Mon','languages',0,{kind:'error',model:'mistral-large-3'}),
C('thesis1','Thesis ch. 3: tighten the related-work section so it reads like one argument instead of a list of papers','Merged the three paragraphs on retrieval into…','Sun','graduation-cap',280,{folder:'thesis'}),
C('thesis2','Counter-arguments to my methodology','Reviewers will likely push on sample size…','Sun','graduation-cap',280,{folder:'thesis'}),
C('recipe','Sunday brunch for eight, one oven','Start the shakshuka base first, then…','Sat','chef-hat',20),
C('bike','Road bike vs gravel for Dalmatian coast roads','For mixed tarmac and gravel, a gravel bike…','Sat','bike',110,{folder:'split'}),
C('regex','Regex that matches Croatian phone numbers','^(\\+385|0)[1-9]\\d{7,8}$ covers most…','Fri','regex|code',30),
C('email','Polite nudge to a client about an overdue invoice','Hi Ivana, just a friendly reminder…','Fri','mail',210,{folder:'client'}),
C('sleep','Why do I wake up at 4 a.m. every night?','A few common causes worth ruling out…','Thu','moon',250),
C('tax','Freelancer taxes in Croatia: paušalni obrt limits','For 2026 the flat-rate threshold is…','Thu','receipt',60,{folder:'client'}),
C('garden','Balcony herbs that survive the bura wind','Rosemary, thyme and oregano are your…','Wed','sprout',130),
C('kotlin','Port this Kotlin coroutine flow to Dart streams','Use a StreamController with onListen…','Wed','braces',30,{project:'launch'}),
C('poem','Short poem for my grandmother\'s 90th birthday','Ninety summers on the island…','Tue','feather',340),
C('reno','Kitchen renovation: order of trades','Electrics and plumbing first, then plaster…','Tue','hammer',40,{project:'reno'}),
C('jp','Explain keigo levels with examples','丁寧語, 尊敬語 and 謙譲語 differ in…','12 Sep','languages',0),
C('pitch','Investor one-pager: tighten the problem statement','Lead with the privacy gap, not the model count…','11 Sep','presentation',190,{project:'launch'}),
C('run','10K plan, 8 weeks, three runs a week','Week 1: two easy 5K runs and one…','10 Sep','footprints',150),
C('sql','Postgres: find duplicate rows ignoring case','SELECT lower(email), count(*) FROM users…','9 Sep','database',210),
C('bday','Gift ideas for a 7-year-old who loves space','A glow-in-the-dark star projector…','8 Sep','rocket',300),
C('wine','Plavac Mali vs Pošip for grilled fish','Pošip, without question. Its acidity…','3 Sep','wine',350),
C('flutter','Flutter: keep scroll position across tab switches','Wrap each tab in a PageStorage with…','1 Sep','smartphone',30,{project:'launch'})
];
const B={p:t=>({t:'p',text:t}),ul:i=>({t:'ul',items:i}),ol:i=>({t:'ol',items:i}),code:(lang,code)=>({t:'code',lang,code})};
function seedMessages(c){
  const U=(text,x={})=>({role:'user',text,time:x.time||'09:40',...x});
  const A=(blocks,x={})=>({role:'assistant',blocks,model:c.model,time:x.time||'09:41',...x});
  switch(c.kind){
  case'reason':return[{sep:'Today'},U('Is 1,000,003 a prime number?'),A([{t:'reason',secs:6,steps:['√1,000,003 ≈ 1000.0015, so I only need to test primes up to 997.','Not even. Digit sum is 4, so not divisible by 3. Doesn\'t end in 0 or 5.','7, 11, 13 … 997: none of them leaves a remainder of 0.']},B.p('**Yes.** 1,000,003 is prime: no prime up to its square root divides it evenly.'),B.p('It is also the smallest prime above one million, which makes it a popular modulus in hashing examples.')])];
  case'files':return[{sep:'Today'},U('Summarize this report in five plain bullets for the board.',{files:[{n:'q3-report.pdf',k:'PDF',i:'file-text'},{n:'whiteboard.jpg',k:'vision',i:'image'}]}),A([B.ul(['Revenue grew **18%** quarter on quarter, mostly from the new annual plans.','Churn fell from 4.1% to 3.2% after the onboarding rework.','Gross margin held at 71% despite higher inference costs.','Hiring is two engineers behind plan; the whiteboard photo shows the revised timeline.','Cash runway is 26 months at the current burn.']),B.p('The whiteboard also lists “ship sync v2” for October; the report does not mention it, so you may want to confirm before the meeting.')])];
  case'code':return[{sep:'Yesterday'},U('Why does the sync pager skip the last page?',{time:'17:02'}),A([B.p('The loop exits when `cursor == null`, but the server sends the final page **together with** a null cursor. You read the cursor first and break before appending that page.'),B.code('dart','while (true) {\n  final page = await api.fetch(cursor: cursor);\n  items.addAll(page.items);   // append first\n  cursor = page.nextCursor;\n  if (cursor == null) break;  // then decide\n}'),B.p('Moving `items.addAll` above the check fixes it. I would also add a test with a single-page response, since that is the case that fails silently.')],{time:'17:03',revs:[1,2]})];
  case'web':return[{sep:'Yesterday'},U('When does the Split–Hvar catamaran leave on Sundays?',{time:'20:14',tools:['web']}),A([B.p('On Sundays the first catamaran from Split to Hvar town leaves at **07:45**[1], with later departures at 11:00 and 16:30 in the summer timetable[2].'),B.p('The winter timetable (from 1 November) drops the 11:00 sailing[1]. Buy tickets online the day before; the 07:45 often sells out on holiday weekends.'),{t:'sources',items:[{n:1,h:'jadrolinija.example.hr'},{n:2,h:'krilo-timetable.example.com'}]}],{time:'20:14'})];
  case'image':return[{sep:'Monday'},U('a lighthouse made of glass, at dusk',{time:'19:20'}),A([{t:'img',label:'Generated image · 1024×1170'},B.p('Here it is. Want a version with the light switched on, or a wider shot with the coastline?')],{time:'19:21'})];
  case'agent':return[{sep:'Today'},U('Find a flat in Split under €900 and draft a message to the best landlord.',{time:'09:10',tools:['agent']}),A([{t:'agent',steps:[{k:'plan',l:'Break the task into 4 steps',s:'done'},{k:'web.search',l:'flats to rent in Split, under €900',s:'done'},{k:'browser.read',l:'3 listings, prices and contact details',s:'done'},{k:'table.compare',l:'rank by price, size and distance to the sea',s:'done'},{k:'gmail.send',l:'waiting for your approval',s:'wait'}]},{t:'approval',tool:'gmail.send',to:'ana.landlord@example.com',subject:'Viewing the flat on Put Firula',body:'Hello Ana, I\'d love to see the flat this week. Would Thursday evening work? I can bring references and the deposit.'}],{time:'09:12'})];
  case'hermes':return[{sep:'Yesterday'},U('Book the cheapest train to Zagreb on Friday',{time:'18:40'}),A([{t:'tool',l:'browser · comparing 6 departures'},B.p('Two fares tie at **€18.50**. Which one should I take?'),{t:'choices',items:['07:12, direct','09:40, one change']}],{time:'18:41'}),U('/steer take the direct one',{time:'18:42'}),A([B.p('Booked the 07:12 direct. Ticket PDF is in your Hermes files.')],{time:'18:43'})];
  case'error':return[{sep:'Monday'},U('Translate the tenancy contract into German, keep the clause numbering.',{time:'11:05',files:[{n:'najam-ugovor.docx',k:'read as text',i:'file-text'}]}),U('Actually only clauses 4 to 9.',{time:'11:06',cancelled:true}),{t:'error',text:'Mistral Large 3 returned 429: rate limited by the provider. Your message was not charged.'}];
  default:return[{sep:'Earlier'},U(c.title,{time:'10:02'}),A([B.p(c.prev.replace('…','.')+' Want me to go deeper on any part of it?')],{time:'10:02'})];
  }
}
const UB_SUGGEST=[{i:'file-search|search',t:'Summarize a document',d:'Drop in a PDF, Word file or CSV',p:'Summarize this document in five plain bullets.'},{i:'code-xml|code',t:'Review my code',d:'Find the bug, explain the fix',p:'Review this function and point out bugs: '},{i:'telescope',t:'Research a topic',d:'Deep Research with sources',p:'Research the pros and cons of heat pumps for a coastal apartment.',tool:'research'},{i:'image',t:'Make an image',d:'With an image model',p:'A lighthouse made of glass, at dusk'}];
function cannedReply(text,opts){
  const t=text.toLowerCase();
  if(opts&&opts.research)return{reason:null,status:'Researching',blocks:[B.p('I looked at 14 sources and kept the 6 most recent. Here is the short version.'),B.ul(['Heat pumps are 2.5–4× more efficient than resistive heating in a mild coastal climate.','Salt air shortens outdoor unit life; look for coated coils and budget for a service every two years.','Noise limits in Croatian apartment blocks usually require the unit on a balcony, not the facade.']),B.p('Payback in Split is roughly 5–7 years compared with electric radiators[1][2].'),{t:'sources',items:[{n:1,h:'energy-agency.example.eu'},{n:2,h:'coastal-hvac.example.com'}]}]};
  if(/code|bug|function|dart|flutter|regex/.test(t))return{blocks:[B.p('Here is a tighter version. The main issue was that the early `return` skipped cleanup.'),B.code('dart','Future<void> save(Draft d) async {\n  final tx = await db.begin();\n  try {\n    await tx.put(d);\n    await tx.commit();\n  } finally {\n    await tx.close();\n  }\n}'),B.p('`finally` runs on every path, so the transaction always closes.')]};
  if(/prime|math|why|how/.test(t))return{reason:4,blocks:[B.p('Short answer: **it depends on the constraint you care about most.** If you tell me which one, I can go into detail.'),B.p('Most people pick speed first, then cost, then quality. That order is usually a mistake for anything you will reuse.')]};
  return{blocks:[B.p('Sure. Here is a first pass you can react to, and I will adjust the tone once you tell me who it is for.'),B.ul(['Keep the first sentence under fifteen words.','Put the ask in the second paragraph, not the last.','End with one concrete next step and a date.']),B.p('Want me to draft the full version now?')]};
}
Object.assign(window,{UB_MODELS,UB_MODEL,provName,UB_FOLDERS,UB_PROJECTS,UB_CONVS0,seedMessages,UB_SUGGEST,cannedReply});

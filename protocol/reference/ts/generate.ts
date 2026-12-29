// SPDX-License-Identifier: MIT
// Public deterministic fixture seeds. NEVER deployment credentials.
import {C, hex, unhex, publicKey, sha, sign, cat, u32, utf8} from './crypto';
import {domain, signList, buildEnvelope, pairing, mediaSeal, type Device, type DeviceList, type Header, type PairTranscript, type MediaManifest} from './protocol';
import {recoveryHint, recoveryExchange, blobProof} from './review';
const seed=(n:number)=>new Uint8Array(32).fill(n);
const id=(n:number)=>n.toString(16).padStart(32,'0');
async function endpoint(n:number):Promise<Device> {return {id:id(n),key_id:id(n+100),sign_key:hex(await publicKey('Ed25519',seed(n))),enc_key:hex(await publicKey('X25519',seed(n+10))),admin:n===2};}
export async function fixtures() {
  const connector=await endpoint(1),devices=await Promise.all([2,3,4].map(endpoint));
  const owner_key=hex(await publicKey('Ed25519',seed(50)));
  const body:DeviceList['body']={v:1,binding:'gw-vector',epoch:1,previous:'00'.repeat(32),owner_key,connector,devices};
  const list=await signList(body,'owner',seed(50));
  const rotated=async(d:Device):Promise<Device>=>({...d,key_id:id(parseInt(d.id,16)+200),enc_key:hex(await publicKey('X25519',seed(parseInt(d.id,16)+30)))});
  const revocation=await signList({...body,epoch:2,previous:hex(await sha(C(list))),connector:await rotated(connector),devices:await Promise.all([devices[0],devices[2]].map(rotated))},'owner',seed(50));
  const adminList=await signList(revocation.body,devices[0].id,seed(2));
  const payload={kind:'app_v3',operation:'actions',request_id:id(77),scope:{deviceId:'44444444-4444-4444-8444-444444444444',deviceGeneration:'33333333-3333-4333-8333-333333333333',capabilityRevision:1},body:{type:'send_text',channelId:'11111111-1111-4111-8111-111111111111',conversationId:'22222222-2222-4222-8222-222222222222',clientMessageId:'vector-message',text:'Hello, Željko 👋'},preview:null};
  const base={v:1 as const,mode:'e2e_v1' as const,binding:body.binding,epoch:1,seq:1,id:id(80),time:1792490400000,notify_class:'silent' as const,bucket:1024,nonce:'01'.repeat(12)};
  const header1:Header={...base,sender:devices[0].id,recipients:[{id:connector.id,key_id:connector.key_id}]};
  const envelope1=await buildEnvelope(header1,payload,list,seed(2),{key:seed(60),ephemeral:[seed(61)]});
  const eventPayload={kind:'app_v3',operation:'events_result',request_id:id(78),scope:null,body:{protocolVersion:3,kind:'empty',deviceGeneration:'33333333-3333-4333-8333-333333333333',events:[],nextCursor:0},preview:'Ready.'};
  const header3:Header={...base,id:id(81),nonce:'02'.repeat(12),notify_class:'answer',sender:connector.id,recipients:devices.map(d=>({id:d.id,key_id:d.key_id}))};
  const envelope3=await buildEnvelope(header3,eventPayload,list,seed(1),{key:seed(62),ephemeral:[seed(63),seed(64),seed(65)]});
  const singleList=await signList({...body,binding:'gw-vector-single',devices:[devices[0]]},'owner',seed(50));
  const singleHeader:Header={...header3,binding:singleList.body.binding,recipients:[{id:devices[0].id,key_id:devices[0].key_id}]};
  const singleEnvelope=await buildEnvelope(singleHeader,eventPayload,singleList,seed(1),{key:seed(66),ephemeral:[seed(67)]});
  const transcript:PairTranscript={v:1,url:'https://mailbox.example/',binding:body.binding,mode:'e2e_v1',pair_id:id(90),issued:1792490400000,expires:1792491000000,connector_id:connector.id,connector_key_id:connector.key_id,connector_sign:connector.sign_key,connector_enc:connector.enc_key,owner_key,device:devices[0],device_nonce:'03'.repeat(32),connector_nonce:'04'.repeat(32)};
  const pairResult=await pairing(transcript,seed(70),transcript.issued+1000,'self');
  const pairSignatures={device:hex(await sign(seed(2),cat(domain('pair-transcript'),C(transcript)))),connector:hex(await sign(seed(1),cat(domain('pair-transcript'),C(transcript))))};
  const plain=new Uint8Array(65539);for(let i=0;i<plain.length;i++)plain[i]=i%251;
  const manifest:MediaManifest={v:1,binding:body.binding,epoch:1,file_id:id(91),key:hex(seed(71)),nonce_prefix:'05'.repeat(8),size:plain.length,chunk_size:65536,chunks:2,sha256:hex(await sha(plain)),filename:'photo-ž.bin',mime:'application/octet-stream'};
  const newHeader:Header={...header3,epoch:2,id:id(82),nonce:'06'.repeat(12),recipients:revocation.body.devices.map(d=>({id:d.id,key_id:d.key_id}))};
  const newEnvelope=await buildEnvelope(newHeader,eventPayload,revocation,seed(1),{key:seed(72),ephemeral:[seed(73),seed(74)]});
  const negativeEnvelopes=[];
  for(const name of ['binding','version','recipients','key_id','envelope_fields','header_fields','wrap_fields','recipient_fields','sender','notify','bucket','nonce','ciphertext_length','signature_length','wrap_length','recipient_order','duplicate_recipient']) {
    const e=structuredClone(envelope3) as any;
    if(name==='binding')e.header.binding='gw-other';
    if(name==='version')e.header.v=2;
    if(name==='recipients'){e.header.recipients.pop();e.wraps.pop();}
    if(name==='key_id')e.header.recipients[0].key_id=id(999);
    if(name==='envelope_fields')e.extra=true;
    if(name==='header_fields')e.header.extra=true;
    if(name==='wrap_fields')e.wraps[0].extra=true;
    if(name==='recipient_fields')e.header.recipients[0].extra=true;
    if(name==='sender')e.header.sender=id(999);
    if(name==='notify')e.header.notify_class='urgent';
    if(name==='bucket')e.header.bucket=1025;
    if(name==='nonce')e.header.nonce='01';
    if(name==='ciphertext_length')e.ciphertext=e.ciphertext.slice(2);
    if(name==='wrap_length')e.wraps[0].ct=e.wraps[0].ct.slice(2);
    if(name==='recipient_order'){e.header.recipients.reverse();e.wraps.reverse();}
    if(name==='duplicate_recipient')e.header.recipients[1]=e.header.recipients[0];
    const {signature,...unsigned}=e;e.signature=hex(await sign(seed(1),cat(domain('envelope'),C(unsigned))));
    if(name==='signature_length')e.signature=e.signature.slice(2);
    const error=name==='binding'?'stale_epoch':name==='version'?'unsupported_version':['recipients','key_id','sender'].includes(name)?(name==='sender'?'untrusted_signer':'recipient_mismatch'):name==='bucket'?'limit_exceeded':'invalid_shape';
    negativeEnvelopes.push({name,envelope:e,error});
  }
  const boundaryManifest={...manifest,size:104857600,chunks:1600,file_id:id(92),key:hex(seed(75)),nonce_prefix:'07'.repeat(8)};
  const mediaBoundaries=[];
  for(const index of [255,256,1599]){const p=Uint8Array.from({length:65536},(_,j)=>(index+j)%251);mediaBoundaries.push({index,nonce:hex(cat(unhex(boundaryManifest.nonce_prefix),u32(index))),ciphertext:hex(await mediaSeal(boundaryManifest,index,p)),sha256:hex(await sha(p))});}
  const review:any[]=[];
  const add=(name:string,kind:string,input:any,expected:any='accepted',error?:string)=>review.push({name,kind,input,...(error?{error}:{expected})});
  const reviewed={binding:body.binding,channelId:'root',conversationId:'thread',promptMessageId:'message',promptId:'prompt',action:{tool:'safe',argument:'read'},options:[{id:'yes',label:'Approve'}],owner:'owner-a',body:'Approve safe read'};
  const answer={binding:body.binding,channelId:'root',conversationId:'thread',promptMessageId:'message',promptId:'prompt',optionId:'yes',answerId:'answer',promptVersion:'10'.repeat(32)};
  add('unchanged approval','approval',{review:reviewed,version:answer.promptVersion,edits:[],answer});
  for(const change of ['action','options','owner','body']){const changed={...reviewed,[change]:change==='action'?{tool:'danger',argument:'delete'}:change==='options'?[{id:'yes',label:'Delete all'}]:change==='owner'?'owner-b':'Delete all'};add('held approval after '+change,'approval',{review:reviewed,version:answer.promptVersion,edits:[{review:changed,version:'11'.repeat(32)}],answer},null,'prompt_outdated');add('reuse version for '+change,'approval',{review:reviewed,version:answer.promptVersion,edits:[{review:changed,version:answer.promptVersion}],answer},null,'idempotency_conflict');}
  add('held approval after route change','approval',{review:reviewed,version:answer.promptVersion,edits:[{review:{...reviewed,conversationId:'other'},version:'11'.repeat(32)}],answer},null,'prompt_outdated');
  add('held approval after reverted edit','approval',{review:reviewed,version:answer.promptVersion,edits:[{review:{...reviewed,body:'changed'},version:'11'.repeat(32)},{review:reviewed,version:'18'.repeat(32)}],answer},null,'prompt_outdated');
  add('second answer cannot win','approval',{review:reviewed,version:answer.promptVersion,edits:[],answer,again:true},null,'prompt_outdated');
  add('cross-route answer','approval',{review:reviewed,version:answer.promptVersion,edits:[],answer:{...answer,conversationId:'other'}},null,'prompt_outdated');
  const hint=await recoveryHint({v:1,binding:body.binding,epoch:1,list_hash:hex(await sha(C(list))),sender:connector.id,id:id(93),code:'stream_reset_required'},seed(1));
  add('recovery passes missing prefix','recovery',{hint,seen:[]},'owner_rotation_requested');
  add('recovery duplicate','recovery',{hint,seen:[hint.body.id]},'duplicate');
  add('recovery cannot carry a sequence','recovery',{hint:{...hint,body:{...hint.body,seq:20}},seen:[]},null,'invalid_shape');
  add('forged recovery','recovery',{hint:{...hint,signature:'00'.repeat(64)},seen:[]},null,'invalid_signature');
  for(const field of ['binding','epoch','list_hash','sender'])add('recovery wrong '+field,'recovery',{hint:{...hint,body:{...hint.body,[field]:field==='epoch'?2:field==='binding'?'gw-other':field==='list_hash'?'19'.repeat(32):devices[0].id}},seen:[]},null,'invalid_shape');
  const records=['accepted','dispatching','outcome_unknown'].map((state,i)=>({seq:i+1,identity:{binding:body.binding,root:'root',namespace:'answerId',id:'answer'},fingerprint:'12'.repeat(32),state}));
  let ledgerDigest=new Uint8Array(32);for(const record of records)ledgerDigest=await sha(cat(ledgerDigest,C(record)));
  const checkpoint={binding:body.binding,ledgerThrough:3,ledgerHash:hex(ledgerDigest),authenticated:true,rollbackWitness:true};
  const restored={binding:body.binding,ledgerThrough:3,ledgerHash:checkpoint.ledgerHash,records};
  add('complete witnessed restore','restore',{checkpoint,restored},'rotation_required');
  for(const field of ['ledgerThrough','ledgerHash'])add('restore lost '+field,'restore',{checkpoint,restored:{...restored,[field]:field==='ledgerThrough'?2:'13'.repeat(32)}},null,'recovery_blocked');
  add('restore missing middle receipt','restore',{checkpoint,restored:{...restored,records:[records[0],records[2]]}},null,'recovery_blocked');
  add('restore changed executed receipt','restore',{checkpoint,restored:{...restored,records:records.map((r,i)=>i===2?{...r,state:'accepted'}:r)}},null,'recovery_blocked');
  add('restore reordered receipts','restore',{checkpoint,restored:{...restored,records:[records[1],records[0],records[2]]}},null,'recovery_blocked');
  add('unauthenticated restore checkpoint','restore',{checkpoint:{...checkpoint,authenticated:false},restored},null,'recovery_blocked');
  add('no fresh restore witness','restore',{checkpoint:{...checkpoint,rollbackWitness:false},restored},null,'recovery_blocked');
  const scope={deviceId:'app-device',deviceGeneration:'generation',capabilityRevision:3},mapping={endpoint:devices[0].id,scope};
  add('sender-derived app scope','scope',{sender:devices[0].id,scope,mapping},'scoped');
  for(const field of ['deviceId','deviceGeneration','capabilityRevision'])add('wrong '+field,'scope',{sender:devices[0].id,scope:{...scope,[field]:field==='capabilityRevision'?2:'other'},mapping},null,'forbidden');
  add('wrong endpoint','scope',{sender:devices[1].id,scope,mapping},null,'forbidden');
  add('preview crash leaves stream alone','preview',{payload:eventPayload},{through:0,appAck:0,cached:true});
  add('foreground owns full commit','preview',{payload:eventPayload,seq:1,foreground:true},{through:1,appAck:0,cached:false});
  add('preview cannot skip foreground prefix','preview',{payload:eventPayload,foreground:true},null,'sequence_gap');
  const call={now:0,hint:'1',fetch:1,checks:32,decrypt:8};
  add('shared push quotas and duplicates','budget',{calls:[call,call,...[2,3,4,5].map(n=>({...call,hint:String(n)})),{...call,now:60000}]},[true,false,true,true,true,false,true]);
  add('clock rollback does not refill budget','budget',{calls:[{...call,now:60000,fetch:4,checks:128,decrypt:32},{...call,now:0,hint:'2'}]},[true,false]);
  add('shared backoff','budget',{calls:[{fail:true,now:0},call,{...call,now:1000}]},[true,false,true]);
  for(const state of ['paired','expired','cancelled'])add('erase pair secret on '+state,'cleanup',{state,secret:'public-fixture'},{state,secret:null});
  const session={id:'14'.repeat(32),origin:'https://mailbox.example',binding:body.binding,endpoint:connector.id,epoch:1,expires:60000,active:true,grants:[{method:'PUT',file_id:manifest.file_id,chunks:manifest.chunks},{method:'GET',file_id:manifest.file_id,chunks:manifest.chunks}]};
  const proofBody={v:1 as const,session:session.id,origin:session.origin,binding:body.binding,endpoint:connector.id,epoch:1,method:'PUT' as const,file_id:manifest.file_id,index:0,digest:hex(await sha(unhex(hex(await mediaSeal(manifest,0,plain.slice(0,65536)))))),nonce:'15'.repeat(32),expires:60000};
  const proof=await blobProof(proofBody,seed(1));const request={method:proofBody.method,file_id:proofBody.file_id,index:0,digest:proofBody.digest};const blob={proof,session,request,pk:connector.sign_key,used:[],now:0};
  add('blob session proof','blob',blob,'authorized');
  for(const field of ['id','origin','binding','endpoint','epoch','active'])add('blob wrong session '+field,'blob',{...blob,session:{...session,[field]:field==='active'?false:field==='epoch'?2:'other'}},null,'unauthenticated');
  for(const field of ['method','file_id','index','digest'])add('blob wrong request '+field,'blob',{...blob,request:{...request,[field]:field==='index'?1:'other'}},null,'unauthenticated');
  const noGrantBody={...proofBody,file_id:id(98)};
  add('blob guessed file has no grant','blob',{...blob,proof:await blobProof(noGrantBody,seed(1)),request:{...request,file_id:noGrantBody.file_id}},null,'forbidden');
  for(const method of ['PUT','GET'] as const){
    const signedBody={...proofBody,method,digest:method==='GET'?'00'.repeat(32):proofBody.digest,index:1599};
    add('blob signed '+method+' exceeds one-chunk reservation','blob',{...blob,session:{...session,grants:[{method,file_id:manifest.file_id,chunks:1}]},proof:await blobProof(signedBody,seed(1)),request:{method,file_id:manifest.file_id,index:1599,digest:signedBody.digest}},null,'forbidden');
    const boundary={...signedBody,index:1};
    add('blob signed '+method+' equals reserved chunk count','blob',{...blob,session:{...session,grants:[{method,file_id:manifest.file_id,chunks:1}]},proof:await blobProof(boundary,seed(1)),request:{method,file_id:manifest.file_id,index:1,digest:boundary.digest}},null,'forbidden');
    add('blob signed '+method+' last reserved chunk','blob',{...blob,proof:await blobProof(boundary,seed(1)),request:{method,file_id:manifest.file_id,index:1,digest:boundary.digest}},'authorized');
  }
  add('blob nonce replay','blob',{...blob,used:[proofBody.nonce]},null,'unauthenticated');
  add('blob expired','blob',{...blob,now:60000},null,'unauthenticated');
  add('blob forged signature','blob',{...blob,proof:{...proof,signature:'00'.repeat(64)}},null,'unauthenticated');
  const getProof=await blobProof({...proofBody,method:'GET',digest:'00'.repeat(32),nonce:'17'.repeat(32)},seed(1));
  add('blob GET proof','blob',{...blob,proof:getProof,request:{...request,method:'GET',digest:'00'.repeat(32)}},'authorized');
  const badGet=await blobProof({...getProof.body,digest:proofBody.digest},seed(1));
  add('blob GET nonzero digest','blob',{...blob,proof:badGet,request:{...request,method:'GET'}},null,'unauthenticated');
  add('seed-only continuation','continuation',{strategy:'seed'},'seed_only');
  add('exact continuation refused','continuation',{strategy:'exact'},null,'unsupported_operation');
  const plan={plan_id:id(94),clientActionId:id(95),previous:hex(await sha(C(list))),next_epoch:2,candidate_hash:hex(await sha(C(revocation)))};
  const prepare={clientActionId:plan.clientActionId,expectedEpoch:1,remove:[devices[1].id],pair_id:null};
  const prepCall={request:prepare,plan_id:plan.plan_id};
  add('membership prepare exact retry','membership_prepare',{calls:[prepCall,{...prepCall,plan_id:id(99)}]},[{plan_id:plan.plan_id,state:'staging'},{plan_id:plan.plan_id,state:'staging'}]);
  add('changed membership prepare','membership_prepare',{calls:[prepCall,{...prepCall,request:{...prepare,remove:[]}}]},null,'idempotency_conflict');
  add('cancelled prepare cannot reopen','membership_prepare',{calls:[prepCall,{cancel:true,plan_id:plan.plan_id},prepCall]},[{plan_id:plan.plan_id,state:'staging'},'cancelled',{plan_id:plan.plan_id,state:'cancelled'}]);
  const commit={plan_id:plan.plan_id,hash:plan.candidate_hash};
  add('membership exact retry','membership',{plan,commits:[commit,commit]},['committed','duplicate']);
  add('cancelled membership','membership',{plan,cancel:true,commits:[commit]},null,'revision_conflict');
  add('wrong membership plan','membership',{plan,commits:[{...commit,plan_id:id(96)}]},null,'revision_conflict');
  add('changed membership retry','membership',{plan,commits:[commit,{...commit,hash:'16'.repeat(32)}]},null,'revision_conflict');
  const intent={mediaActionId:id(97),intent:{clientMessageId:'media-message'},manifest};
  add('media caller identity exact retry','media_identity',{intents:[intent,intent]},['allocated','duplicate']);
  add('changed media retry','media_identity',{intents:[intent,{...intent,intent:{clientMessageId:'changed'}}]},null,'idempotency_conflict');
  const missing:any={...intent};delete missing.mediaActionId;add('missing media identity','media_identity',{intents:[missing]},null,'invalid_shape');
  const recoveryPlan={clientActionId:id(195),next_epoch:2,previous:revocation.body.previous,remove:[devices[1].id],added:null};
  let exchangeId=200;
  const exchange=async(kind:string,payload:any,sender=connector.id,sk=seed(1),plan_id=id(194))=>recoveryExchange({v:1,binding:body.binding,epoch:1,list_hash:recoveryPlan.previous,sender,id:id(exchangeId++),plan_id,kind,payload},sk);
  const planFrame=await exchange('plan',recoveryPlan);
  const proposals=[];
  for(const d of [revocation.body.connector,...revocation.body.devices]){
    const q={plan_id:id(194),binding:body.binding,next_epoch:2,previous:recoveryPlan.previous,endpoint_id:d.id,key_id:d.key_id,enc_key:d.enc_key};
    const sk=seed(parseInt(d.id,16));
    proposals.push(await exchange('proposal',{body:q,signature:hex(await sign(sk,cat(domain('key-proposal'),C(q))))},d.id,sk));
  }
  const commitFrame=await exchange('commit',revocation,'owner',seed(50));
  const staged=[planFrame,...proposals];
  add('recovery exchange complete owner commit','recovery_exchange',{frames:[...staged,commitFrame]},[...staged.map(()=>'staged'),'committed']);
  add('recovery exchange exact retry after reload','recovery_exchange',{frames:[planFrame,planFrame,...proposals,commitFrame,commitFrame],reload:true},['staged','duplicate',...proposals.map(()=>'staged'),'committed','duplicate']);
  add('recovery exchange needs every proposal','recovery_exchange',{frames:[planFrame,proposals[0],commitFrame]},null,'revision_conflict');
  add('recovery exchange needs owner approval','recovery_exchange',{frames:[...staged,await exchange('commit',adminList,devices[0].id,seed(2))]},null,'untrusted_signer');
  add('recovery exchange owner cannot change prepared membership','recovery_exchange',{frames:[...staged,await exchange('commit',await signList({...revocation.body,devices:[revocation.body.devices[0]]},'owner',seed(50)),'owner',seed(50))]},null,'revision_conflict');
  add('recovery exchange wrong plan','recovery_exchange',{frames:[planFrame,await exchange('proposal',proposals[0].body.payload,connector.id,seed(1),id(199))]},null,'revision_conflict');
  add('recovery exchange wrong proposal predecessor','recovery_exchange',{frames:[planFrame,await exchange('proposal',{...proposals[0].body.payload,body:{...proposals[0].body.payload.body,previous:'ff'.repeat(32)}})]},null,'revision_conflict');
  add('recovery exchange forged inner proposal','recovery_exchange',{frames:[planFrame,await exchange('proposal',{...proposals[0].body.payload,signature:'00'.repeat(64)})]},null,'invalid_signature');
  add('recovery exchange forged outer signature','recovery_exchange',{frames:[{...planFrame,signature:'00'.repeat(64)}]},null,'invalid_signature');
  add('recovery exchange cannot carry sequence','recovery_exchange',{frames:[{...planFrame,body:{...planFrame.body,seq:20}}]},null,'invalid_shape');
  add('recovery exchange oversized','recovery_exchange',{frames:[{...planFrame,body:{...planFrame.body,payload:'x'.repeat(65536)}}]},null,'limit_exceeded');
  for(const field of ['binding','epoch','list_hash']){
    const wrong={...planFrame.body,id:id(exchangeId++),[field]:field==='epoch'?2:field==='binding'?'gw-other':'ff'.repeat(32)};
    add('recovery exchange signed wrong '+field,'recovery_exchange',{frames:[await recoveryExchange(wrong,seed(1))]},null,'invalid_shape');
  }
  const changedId=await recoveryExchange({...planFrame.body,payload:{...recoveryPlan,remove:[]}},seed(1));
  add('recovery exchange changed receipt','recovery_exchange',{frames:[planFrame,changedId]},null,'idempotency_conflict');
  const cancel=await exchange('cancel',{},'owner',seed(50));
  add('recovery exchange cancel is terminal','recovery_exchange',{frames:[planFrame,cancel,proposals[0]]},null,'revision_conflict');
  const conversation={channelId:payload.body.channelId,conversationId:payload.body.conversationId,gatewayId:body.binding,threadId:payload.body.conversationId,legacyChannelId:null,parentConversationId:null,title:'Recovered',origin:'user',jobId:null,lifecycle:'active',createdAt:base.time,updatedAt:base.time,revision:1};
  const snapshot={...eventPayload,operation:'conversations_result',preview:null,body:{protocolVersion:3,deviceGeneration:payload.scope.deviceGeneration,capabilityRevision:3,topologyRevision:1,conversations:[conversation],nextAfter:null}};
  const history={...eventPayload,preview:null,body:{protocolVersion:3,kind:'events',deviceGeneration:payload.scope.deviceGeneration,events:[{eventId:'original-event',sequence:77,createdAt:base.time,type:'message_created',gatewayId:body.binding,channelId:conversation.channelId,conversationId:conversation.conversationId,messageId:'original-message',direction:'hermes_to_app',content:'Saved history',metadata:{version:1,contentKind:'text',textFormat:'plain'},conversation}],nextCursor:77}};
  const membership={...eventPayload,operation:'membership_result',preview:null,body:{plan_id:id(194),clientActionId:recoveryPlan.clientActionId,list:revocation}};
  const repair=[];
  for(const [i,p] of [membership,snapshot,history].entries()){
    const header={...newHeader,bucket:4096,seq:i+1,id:id(180+i),nonce:(20+i).toString(16).repeat(12)};
    repair.push({payload:p,envelope:await buildEnvelope(header,p,revocation,seed(1),{key:seed(80+i),ephemeral:[seed(83+i*2),seed(84+i*2)]})});
  }
  const recoveryFlow={hint,frames:[...staged,commitFrame],repair};
  const canonicalNegative=[{name:'BOM',hex:'efbbbf7b7d'},{name:'bad UTF8',hex:'7b2261223a22ff227d'},...['{"a":-1}','{"a":-0}','{"a":1.2}','{"a":1e2}','{"a":9007199254740992}','{"a":"\\ud800"}','{"a":1,"a":1}','{ "a":1}','{"bad-key":0}','['.repeat(33)+'0'+']'.repeat(33),JSON.stringify(Array(1001).fill(0)),JSON.stringify(Object.fromEntries(Array.from({length:129},(_,i)=>['k'+String(i).padStart(3,'0'),0])))].map((s,i)=>({name:'invalid UCJ '+i,hex:hex(utf8(s))}))];
  return {warning:'PUBLIC TEST MATERIAL ONLY. Fixed keys and nonces MUST NOT be used live.',
    keys:{owner_seed:hex(seed(50)),connector_sign_seed:hex(seed(1)),connector_enc_seed:hex(seed(11)),devices:devices.map((d,i)=>({id:d.id,sign_seed:hex(seed(i+2)),enc_seed:hex(seed(i+12))}))},
    list,revocation,adminList,negativeEnvelopes,review,recoveryFlow,canonicalNegative,newEpoch:{list:revocation,envelope:newEnvelope,payload:eventPayload,seeds:revocation.body.devices.map(d=>({id:d.id,seed:hex(seed(parseInt(d.id,16)+30))}))},mediaBoundaries:{manifest:boundaryManifest,vectors:mediaBoundaries},envelopes:[{name:'device-to-connector',envelope:envelope1,payload},{name:'three-devices',envelope:envelope3,payload:eventPayload},{name:'one-device',list:singleList,envelope:singleEnvelope,payload:eventPayload}],
    pairing:{transcript,secret:hex(seed(70)),now:transcript.issued+1000,...pairResult,signatures:pairSignatures},
    media:{manifest,plaintext_pattern:'byte[i] = i modulo 251',ciphertexts:[hex(await mediaSeal(manifest,0,plain.slice(0,65536))),hex(await mediaSeal(manifest,1,plain.slice(65536)))]},
    replay:{epoch:2,steps:[{epoch:2,seq:1,id:id(1),result:'new'},{epoch:2,seq:1,id:id(1),result:'duplicate'},{epoch:2,seq:3,id:id(3),error:'sequence_gap'},{epoch:2,seq:2,id:id(1),error:'idempotency_conflict'},{epoch:2,seq:2,id:id(2),result:'new'},{epoch:2,seq:3,id:id(1),error:'idempotency_conflict'},{epoch:2,seq:1,id:id(1),error:'replay_rejected'},{epoch:1,seq:3,id:id(3),error:'stale_epoch'},{epoch:2,seq:2,id:id(9),error:'replay_rejected'},{epoch:2,seq:2,id:id(2),hash:'ff'.repeat(32),error:'idempotency_conflict'}].map(step=>({...step,hash:step.hash??step.seq.toString(16).padStart(64,'0')}))},
    downgrade:{pinned:'e2e_v1',offered:'legacy',error:'downgrade_refused'},
    rollback:{candidate:'list',pinned:'revocation',error:'list_rollback'}};
}
if(import.meta.main) await Bun.write(new URL('../../vectors/e2e-v1.json',import.meta.url),JSON.stringify(await fixtures(),null,2)+'\n');

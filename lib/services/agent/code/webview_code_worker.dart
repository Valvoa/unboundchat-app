// SPDX-License-Identifier: MIT
import 'dart:convert';

/// Trusted host command; guest code runs in a separate Worker global scope.
const codeWorkerStopScript =
    "Object.defineProperty(globalThis,'ubCodeStopped',{value:true});"
    'globalThis.ubCodeStop?.();';

/// Hosts one Android code worker without running guest code on the page thread.
///
/// Only the transferred private port carries RPC/results. Library postMessage
/// traffic has no host handler. Dart still owns permission and effect joins;
/// Worker termination alone does not prove native WebView retirement.
String codeWorkerHostBody(String guestBody) {
  final worker = _workerBootstrap.replaceFirst(
    'GUEST_BODY',
    jsonEncode(guestBody),
  );
  return '''
if(globalThis.ubCodeStopped)return {ok:false,result:null,console:[],output_files:[],cancelled:true};
const bridge=new MessageChannel();
const url=URL.createObjectURL(new Blob([${jsonEncode(worker)}],{type:'text/javascript'}));
let worker;
try {worker=new Worker(url);}
catch(error){
  bridge.port1.close();bridge.port2.close();URL.revokeObjectURL(url);
  return {ok:false,result:null,console:[],output_files:[],error:{
    name:error?.name==='SecurityError'?'WorkerPolicyError':'WorkerStartError',
    message:error?.name==='SecurityError'?'Code worker blocked by policy.':'Code worker unavailable.'
  }};
}
return await new Promise(resolve=>{
  let closed=false,admitted=0;
  const finish=value=>{
    if(closed)return;
    closed=true;
    worker.terminate();bridge.port1.close();URL.revokeObjectURL(url);
    resolve(value);
  };
  const failure=(message='Code worker protocol violation.')=>finish({ok:false,result:null,console:[],output_files:[],error:{name:'WorkerError',message}});
  Object.defineProperty(globalThis,'ubCodeStop',{
    value:()=>finish({ok:false,result:null,console:[],output_files:[],cancelled:true}),
    configurable:false,writable:false
  });
  worker.onerror=()=>failure('Code worker failed.');
  worker.onmessageerror=()=>failure();
  bridge.port1.onmessageerror=()=>failure();
  bridge.port1.onmessage=async event=>{
    const msg=event.data;
    if(closed)return;
    if(!msg || typeof msg!=='object'){failure();return;}
    if(msg.type==='result'){finish(msg.value);return;}
    if(msg.type==='failure'){failure();return;}
    if(msg.type!=='rpc' || !rpcEnabled || !Number.isSafeInteger(msg.id) || msg.id!==admitted+1 || msg.id>50 ||
       typeof msg.name!=='string' || !msg.args || typeof msg.args!=='object' || Array.isArray(msg.args)){
      failure();return;
    }
    admitted++;
    let reply;
    try {reply=await window.flutter_inappwebview.callHandler('ub_tool',msg.name,msg.args);}
    catch(error){
      reply={error:'Tool RPC unavailable.',error_type:error instanceof TypeError?'rpc_type_error':'rpc_bridge_failed'};
    }
    if(!closed){
      try {bridge.port1.postMessage({type:'rpc_reply',id:msg.id,reply});}
      catch(error){failure();}
    }
  };
  try {worker.postMessage({type:'run',args:{code,inputs,rpcEnabled,stdlibSource,pdfSource,pdfWorkerSource,xlsxSource}},[bridge.port2]);
    // Structured cloning is complete; drop the page's large input/library copies.
    code='';inputs=null;stdlibSource=pdfSource=pdfWorkerSource=xlsxSource='';
  }
  catch(error){failure();}
});
''';
}

const _workerBootstrap = r'''
// Install the port before loading any library, keeping it in this closure.
// Guest timer errors must not replace the completed cell or its output.
self.addEventListener('error',event=>event.preventDefault());
const stringify=JSON.stringify.bind(JSON),parse=JSON.parse.bind(JSON),isArray=Array.isArray.bind(Array);
const readData=Object.getOwnPropertyDescriptor(MessageEvent.prototype,'data').get;
self.addEventListener('message',async event=>{
  event.stopImmediatePropagation();
  const port=event.ports[0],msg=readData.call(event);
  if(!port || msg?.type!=='run')return;
  const send=port.postMessage.bind(port);
  let sequence=0;
  const waiting=new Map();
  const take=waiting.get.bind(waiting),remove=waiting.delete.bind(waiting),put=waiting.set.bind(waiting);
  Object.defineProperty(globalThis,'ubWorkerRpc',{
    value:(name,args)=>new Promise(resolve=>{
      if(sequence>=50){resolve({error:'Tool call limit reached.'});return;}
      let normalized;
      // Android rejects values JSON would silently drop on other platforms.
      // The new rpc_type_error reply gives guest code ToolBridgeTypeError.
      try {
        normalized=parse(stringify(args,(_,value)=>{
          const type=typeof value;
          if(type==='function'||type==='symbol'||type==='bigint')throw new TypeError();
          return value;
        }));
        if(!normalized || typeof normalized!=='object' || isArray(normalized))throw new TypeError();
      } catch(error) {
        resolve({error:'Tool arguments could not be sent.',error_type:'rpc_type_error'});return;
      }
      const id=sequence+1;
      try {send({type:'rpc',id,name,args:normalized});}
      catch(error){resolve({error:'Tool arguments could not be sent.',error_type:'rpc_type_error'});return;}
      sequence=id;put(id,resolve);
    }),configurable:false,writable:false
  });
  port.onmessage=event=>{
    const msg=readData.call(event);
    if(msg?.type!=='rpc_reply')return;
    const reply=take(msg.id);
    if(reply){remove(msg.id);reply(msg.reply);}
  };
  try {
    const execute=new (Object.getPrototypeOf(async function(){}).constructor)(
      'code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',GUEST_BODY);
    const a=msg.args;
    const value=await execute(a.code,a.inputs,a.rpcEnabled,a.stdlibSource,a.pdfSource,a.pdfWorkerSource,a.xlsxSource);
    send({type:'result',value});
  }catch(error){send({type:'failure'});}
},{once:true});
''';

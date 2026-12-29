// SPDX-License-Identifier: MIT
const {test} = require('node:test');
const assert = require('node:assert/strict');
const {readFileSync} = require('node:fs');
const vm = require('node:vm');

function host({holdWrites=false}={}) {
  const events=[],keys=[],inputs={};
  const canvas=()=>({width:20,height:20,getContext:()=>({clearRect(){}})});
  const visible=canvas(), back=canvas();
  const keyboard={value:'',focus(){this.focused=true;},blur(){this.focused=false;},
    setSelectionRange(){},setAttribute(){},addEventListener(name,fn){inputs[name]=fn;}};
  const screen={replaceChildren(){}};
  const document={querySelectorAll:()=>[visible],getElementById:id=>id==='keyboard'?keyboard:screen};
  let client;
  class RFB {
    constructor(_,channel) {
      client=this;this.channel=channel;
      this._canvas=visible;this._display={_backbuffer:back,_renderQ:[]};
      this._sock={rQlen:()=>0,_rQ:new Uint8Array(3),_sQ:new Uint8Array(3)};
      channel.onmessage=()=>{};
    }
    disconnect(){this.closed=true;}
    addEventListener(){}
    sendKey(value){if(!this.viewOnly)keys.push(value);}
  }
  RFB.messages={clientEncodings(){}};
  const window={addEventListener(){},flutter_inappwebview:{callHandler(name,value){
    events.push({name,value});
    if(name==='desktopRfb'&&holdWrites)return new Promise(()=>{});
    return Promise.resolve(true);
  }}};
  const source=readFileSync('tool/desktop_viewer/host.js','utf8').replace(/^import .*;\n/gm,'');
  vm.runInNewContext(source,{window,document,RFB,Keysyms:{lookup:n=>n},initLogging(){},Uint8Array,
    btoa:s=>Buffer.from(s,'binary').toString('base64'),atob:s=>Buffer.from(s,'base64').toString('binary')});
  return {window,keyboard,inputs,events,keys,visible,back,client:()=>client};
}
test('Watch cannot focus a keyboard or generate input',()=>{
  const h=host();h.window.desktopStart(false);
  assert.equal(h.window.desktopKeyboard('Keyboard'),false);
  h.inputs.input({data:'x',inputType:'insertText'});
  assert.equal(h.keys.length,0);
});
test('control sends ordinary keys; clipboard and composing text stay blocked',()=>{
  const h=host();h.window.desktopStart(true);
  assert.equal(h.window.desktopKeyboard('Keyboard'),true);
  h.inputs.input({data:'ab',inputType:'insertText'});
  assert.deepEqual(h.keys,[97,98]);assert.equal(h.keyboard.value,' ');
  h.inputs.input({data:'secret',inputType:'insertFromPaste'});
  h.inputs.input({data:'unfinished',inputType:'insertText',isComposing:true});
  assert.deepEqual(h.keys,[97,98]);
  h.inputs.input({inputType:'deleteContentBackward'});
  h.inputs.keydown({key:'Enter',preventDefault(){}});
  assert.deepEqual(h.keys,[97,98,0xff08,0xff0d]);
});
test('retirement clears visible and hidden canvases, input, queues and focus',()=>{
  const h=host();h.window.desktopStart(true);h.window.desktopKeyboard('Keyboard');
  h.keyboard.value='private';h.window.desktopClear();
  assert.equal(h.visible.width,0);assert.equal(h.back.width,0);
  assert.equal(h.keyboard.value,'');assert.equal(h.keyboard.focused,false);
  h.inputs.input({data:'late',isComposing:true});assert.equal(h.keys.length,0);
});
test('oversized bridge input fails closed; live queue cannot exceed 1 MiB',()=>{
  const h=host({holdWrites:true});h.window.desktopStart(true);
  for(let i=0;i<17;i++)h.client().channel.send(new Uint8Array(65536));
  assert.ok(h.events.some(e=>e.name==='desktopStatus'&&e.value==='failed'));
  assert.equal(h.visible.width,0);
  assert.equal(h.window.desktopReceive('A'.repeat(87385)),false);
});

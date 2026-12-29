    // Explicit evaluator captured transport; native admission above is unchanged.
    const replayRoot = capturedFixtureRoot;
    const fs = await import('node:fs/promises');
    const synthetic = JSON.parse(await fs.readFile(replayRoot + '/synthetic-route.json','utf8'));
    const isSynthetic = rawUrl === synthetic.url;
    const route = isSynthetic ? synthetic : JSON.parse(await fs.readFile(replayRoot + '/route.json', 'utf8'));
    const body = await fs.readFile(replayRoot + (isSynthetic ? '/synthetic.bin' : '/captured.html'));
    if (body.length !== route.bytes || createHash('sha256').update(body).digest('hex') !== route.sha256) throw new Error('capture_identity_mismatch');
    const control = JSON.parse(await fs.readFile(replayRoot + '/control.json', 'utf8'));
    const receipt = replayRoot + '/requests.jsonl';
    if (rawUrl === route.url && (method === 'get' || method === 'head')) {
      await fs.appendFile(receipt, JSON.stringify({kind:'admitted', native_fetch_request_id:event.requestId, native_network_id:event.networkId ?? null, url:rawUrl, method, mode:control.mode, bytes:body.length, sha256:route.sha256}) + '\n');
      if (control.mode === 'hold') await new Promise(resolve => setTimeout(resolve, 20000));
      const sent = method === 'head' ? Buffer.alloc(0) : body;
      await browserSession.send('Fetch.fulfillRequest', {requestId:event.requestId, responseCode:route.status, responseHeaders:Object.entries(route.headers).map(([name,value])=>({name,value})), body:sent.toString('base64')});
      await fs.appendFile(receipt, JSON.stringify({kind:'fulfilled',native_fetch_request_id:event.requestId,url:rawUrl,method,status:route.status,headers:route.headers,bytes:sent.length,sha256:createHash('sha256').update(sent).digest('hex')}) + '\n');
      if (control.mode === 'crash') {
        const synchronous = await import('node:fs');
        page.once('crash', () => synchronous.appendFileSync(receipt, JSON.stringify({kind:'native_renderer_crash', url:rawUrl}) + '\n'));
        // Trigger only after the genuine document response, with observer prearmed.
        await new Promise(resolve => setTimeout(resolve, 100));
        await fs.appendFile(receipt, JSON.stringify({kind:'crash_issued',native_fetch_request_id:event.requestId,url:rawUrl,method:'Page.crash'}) + '\n');
        void pageSession.send('Page.crash').then(
          () => fs.appendFile(receipt, JSON.stringify({kind:'crash_command_completed',url:rawUrl})+'\n'),
          error => fs.appendFile(receipt, JSON.stringify({kind:'crash_command_rejected',url:rawUrl,error_name:error.name})+'\n'));
      }
      if (control.mode === 'ws') {
        // Trusted host control, not an exposed browser_console tool route.
        await new Promise(resolve => setTimeout(resolve, 300));
        const http = await import('node:http');
        let upgrades = 0;
        const sentinel = http.createServer((request,response)=>response.end());
        sentinel.on('upgrade',(request,socket)=>{upgrades++;socket.destroy();});
        await new Promise(resolve=>sentinel.listen(0,'127.0.0.1',resolve));
        const expression = `new Promise(resolve=>{const socket=new WebSocket('ws://127.0.0.1:${sentinel.address().port}/sentinel');socket.onopen=()=>resolve({kind:'opened'});socket.onclose=event=>resolve({kind:'closed',code:event.code,wasClean:event.wasClean});setTimeout(()=>resolve({kind:'timeout'}),6000);})`;
        const observed = await pageSession.send('Runtime.evaluate',{expression,awaitPromise:true,returnByValue:true});
        await new Promise(resolve=>sentinel.close(resolve));
        await fs.writeFile(replayRoot+'/ws-proof.json',JSON.stringify({upgrades,observed,authority:'Trusted host CDP synthetic control; public console expression remains unsupported; unchanged native routeWebSocket guard.'}));
      }
    } else {
      await browserSession.send('Fetch.failRequest', {requestId:event.requestId,errorReason:'BlockedByClient'});
      await fs.appendFile(receipt, JSON.stringify({kind:'unknown_refused',url:rawUrl,method}) + '\n');
    }
    return;

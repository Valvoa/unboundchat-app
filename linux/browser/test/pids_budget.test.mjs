import assert from 'node:assert/strict';
import { readFile, writeFile, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { test } from 'node:test';
import { DriverClient, createBrowserFixtureDirectory, NATIVE_TEST_TIMEOUT_MS } from './support.mjs';

// pids counts threads as well as processes. Exercise all eight admitted tabs
// with distinct cross-site renderers and a live download, not eight blank tabs.
test('browser task cap covers eight tabs, sixteen cross-site frames and a download',
  { timeout: NATIVE_TEST_TIMEOUT_MS * 2 }, async t => {
    const servers = [];
    const frames = new Set();
    async function serve(host, handler) {
      const server = createServer(handler);
      servers.push(server);
      await new Promise(resolve => server.listen(0, host, resolve));
      return `http://${host}:${server.address().port}`;
    }
    t.after(async () => {
      await Promise.all(servers.map(server => {
        server.closeAllConnections();
        return new Promise(resolve => server.close(resolve));
      }));
    });
    const children = [];
    for(let i=0;i<16;i++) children.push(await serve(`127.0.0.${i+2}`, (request,response) => {
      frames.add(i);
      response.setHeader('Content-Type','text/html');
      response.end(`<title>Child ${i}</title><p>Child ready</p>`);
    }));
    let downloading = false;
    let finishDownload;
    const sites = [];
    for(let i=0;i<8;i++) sites.push(await serve(`127.0.0.${i+18}`, (request,response) => {
      if(request.url === '/download') {
        downloading = true;
        response.writeHead(200, { 'Content-Type':'application/octet-stream',
          'Content-Disposition':'attachment; filename="budget.bin"' });
        response.write(Buffer.alloc(64 * 1024));
        // Keep the actual writer alive while measuring renderer pressure.
        const timer=setInterval(()=>response.write(Buffer.alloc(1024)),50);
        response.once('close',()=>clearInterval(timer));
        finishDownload=()=>{clearInterval(timer);response.end();};
        return;
      }
      response.setHeader('Content-Type','text/html');
      response.end(`<title>Tab ${i}</title><iframe src="${children[i*2]}"></iframe>
        <iframe src="${children[i*2+1]}"></iframe><a href="/download" download>Download budget</a>`);
    }));
    const root = await createBrowserFixtureDirectory('browser-pids-');
    t.after(()=>rm(root,{recursive:true,force:true}));
    const wrapper=join(root,'site-isolation');
    const executable=process.env.UNBOUND_TEST_CHROMIUM;
    assert.ok(executable,'explicit pinned Chromium required');
    await writeFile(wrapper,`#!/bin/sh\nexec '${executable.replaceAll("'","'\\''")}' --site-per-process "$@"\n`,{mode:0o700});
    const client=new DriverClient({authorize:()=>({allow:true})});
    t.after(async()=>{if(client.child.exitCode===null)await client.close();});
    const metrics=async()=>Object.fromEntries(await Promise.all(
      ['pids.max','pids.peak','pids.events','memory.peak'].map(async name=>
        [name,(await readFile(`${client.nativeOwner.cgroup}/${name}`,'utf8')).trim()])));
    try {
      await client.start({executable:wrapper,agentName:'__ubcAx_pids'});
      assert.ok((await client.command('navigate',{url:sites[0]})).result);
      for(const url of sites.slice(1)) assert.ok((await client.command('tabsOpen',{url,activate:false})).result);
      assert.equal((await client.command('tabsOpen',{url:sites[0]})).error?.code,'tab_limit');
      const snap=(await client.command('axSnapshot',{})).result;
      const ref=snap.nodes.find(n=>n.name==='Download budget' && n.actionable).ref;
      await client.command('axAct',{doc:snap.doc,ref,action:'click'});
      const deadline=Date.now()+10000;
      while((frames.size!==16 || !downloading) && Date.now()<deadline) await new Promise(resolve=>setTimeout(resolve,25));
      assert.equal(frames.size,16);
      assert.equal(downloading,true);
      const measured=await metrics();
      t.diagnostic(JSON.stringify(measured));
      assert.equal(measured['pids.max'],'512');
      assert.equal(measured['pids.events'],'max 0','no renderer thread may hit the hard cap');
      assert.ok(Number(measured['pids.peak'])<512);
    } finally {
      if(!client.nativeOwner.cleaned)t.diagnostic(JSON.stringify(await metrics()));
      if(finishDownload && !client.nativeOwner.cleaned) {
        finishDownload();
        let files=[];
        const deadline=Date.now()+10000;
        while(!files.length && Date.now()<deadline) {
          files=(await client.command('take_downloads',{})).result;
          if(!files.length)await new Promise(resolve=>setTimeout(resolve,25));
        }
        assert.equal(files.length,1,'the measured native download must finish before teardown');
        assert.ok((await client.command('ack_download',{path:files[0].path})).result.removed);
      }
    }
  });

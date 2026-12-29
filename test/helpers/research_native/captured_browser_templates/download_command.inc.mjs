async function instrumentDeclared(command) {
        // Declared zero-inference instrumentation: hold genuine native dispatch, never replace its result.
        const controlFs = await import('node:fs/promises');
        const holdRoot = capturedFixtureRoot;
        const declared = JSON.parse(await controlFs.readFile(holdRoot+'/control.json','utf8'));
        await controlFs.appendFile(holdRoot+'/requests.jsonl',JSON.stringify({kind:'native_command_admitted',command_id:command.id,method:command.method})+'\n');
        if (declared.native_dialog === true && command.method === 'dialogState' && !hostDialogTriggered) {
          hostDialogTriggered = true;
          const observed = new Promise((resolve, reject) => {
            page.once('dialog', dialog => controlFs.appendFile(holdRoot+'/requests.jsonl', JSON.stringify({kind:'actual_native_dialog',type:dialog.type(),command_id:command.id})+'\n').then(resolve, reject));
          });
          await Promise.all([
            observed,
            pageSession.send('Runtime.evaluate',{expression:"setTimeout(()=>alert('Controlled cancellation dialog'),0)",awaitPromise:false}),
          ]);
          await controlFs.appendFile(holdRoot+'/requests.jsonl',JSON.stringify({kind:'host_synthetic_dialog_triggered',command_id:command.id})+'\n');
        }
        if (declared.synthetic_download === true && command.method === 'take_downloads' && !hostDialogTriggered) {
          hostDialogTriggered = true;
          const route = JSON.parse(await controlFs.readFile(holdRoot+'/synthetic-route.json','utf8'));
          await controlFs.appendFile(holdRoot+'/requests.jsonl', JSON.stringify({kind:'host_synthetic_download_trigger',url:route.url,command_id:command.id})+'\n');
          let guid;
          let progress;
          const began = event => { if (event.url === route.url) guid = event.guid; };
          const completed = new Promise((resolve, reject) => {
            progress = event => {
              if (event.guid !== guid || !['completed', 'canceled'].includes(event.state)) return;
              if (event.state !== 'completed') { reject(new Error('synthetic_download_cancelled')); return; }
              // The production progress listener already registered finish's
              // exact copy/descriptor joins before this observer is called.
              Promise.all([...downloads.tasks]).then(resolve, reject);
            };
          });
          browserSession.on('Browser.downloadWillBegin', began);
          browserSession.on('Browser.downloadProgress', progress);
          try {
            await Promise.all([
              completed,
              pageSession.send('Runtime.evaluate',{expression:`(()=>{const a=document.createElement('a');a.href=${JSON.stringify(route.url)};a.download='synthetic-control.bin';document.body.append(a);a.click();a.remove();})()`,awaitPromise:false}),
            ]);
          } finally {
            browserSession.off('Browser.downloadWillBegin', began);
            browserSession.off('Browser.downloadProgress', progress);
          }
          await controlFs.appendFile(holdRoot+'/requests.jsonl', JSON.stringify({kind:'actual_download_ready',count:downloads.completed.length})+'\n');
        }
        if (declared.mode === 'held_extras' && command.method === declared.hold_method) {
          heldCommandOccurrence++;
          if (heldCommandOccurrence === declared.hold_occurrence) {
            await controlFs.appendFile(holdRoot+'/requests.jsonl',JSON.stringify({kind:'held_native_command',command_id:command.id,method:command.method,arguments_sha256:createHash('sha256').update(JSON.stringify(command.params)).digest('hex')})+'\n');
            // Only the real close path releases held native dispatch.
            await capturedShutdown;
            assertOpen();
          }
        }
}


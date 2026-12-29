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


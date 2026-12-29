# SPDX-License-Identifier: MIT
"""Derive controlled replay from reviewed current browser code, never authority."""
import argparse
import hashlib
import json
from pathlib import Path


def sha(body):
    return hashlib.sha256(body).hexdigest()


def replace_once(source, anchor, replacement):
    if source.count(anchor) != 1:
        raise ValueError('controlled_browser_anchor_changed')
    return source.replace(anchor, replacement, 1)


def derive(repository, variant):
    if variant not in {'captured', 'extras', 'download'}:
        raise ValueError('controlled_browser_variant')
    repository = Path(repository)
    templates = repository / 'test/helpers/research_native/captured_browser_templates'
    metadata = json.loads((templates / 'provenance.json').read_text())['current_derivation']
    original = (repository / 'linux/browser/driver.mjs').read_bytes()
    if sha(original) != metadata['production_sha256']:
        raise ValueError('controlled_browser_production_changed')
    for name, expected in metadata['unchanged_siblings'].items():
        if sha((repository / 'linux/browser' / name).read_bytes()) != expected:
            raise ValueError('controlled_browser_sibling_changed')
    hooks = {}
    for name in [f'{variant}_route.inc.mjs', *([] if variant == 'captured' else [f'{variant}_command.inc.mjs'])]:
        body = (templates / name).read_bytes()
        if sha(body) != metadata['hook_sha256'][name]:
            raise ValueError('controlled_browser_hook_changed')
        hooks[name] = body.decode('utf-8').replace('page.once(', 'tabState().page.once(').replace('pageSession.send(', 'tabState().pageSession.send(')
    source = original.decode('utf-8')
    source = replace_once(source,
        "    await browserSession.send('Fetch.continueRequest', { requestId: event.requestId });\n    return;",
        hooks[f'{variant}_route.inc.mjs'].rstrip())
    if variant != 'captured':
        source = replace_once(source, '    void executeCommand(value.method, value.params).then(',
                              '    void (async () => { await instrumentDeclared(value); assertOpen(); return executeCommand(value.method, value.params); })().then(')
        source = replace_once(source, 'async function drainCommands() {',
                              hooks[f'{variant}_command.inc.mjs'] + '\nasync function drainCommands() {')
        source = replace_once(source, '        result = await executeCommand(command.method, command.params);',
                              '        await instrumentDeclared(command);\n        result = await executeCommand(command.method, command.params);')
    if variant == 'download':
        source = replace_once(source, 'function closeFromCommand(id) {\n  if (closeStarted) return closeStarted;\n  closing = true;',
                              'function closeFromCommand(id) {\n  if (closeStarted) return closeStarted;\n  closing = true;\n  capturedShutdownResolve();\n  capturedAppendFileSync(capturedFixtureRoot + \'/requests.jsonl\', JSON.stringify({kind:\'actual_native_shutdown_entered\',reason:\'command\',command_id:id}) + \'\\n\');')
        source = replace_once(source, 'async function shutdown(reason) {\n  if (closeStarted) return closeStarted;\n  closing = true;',
                              'async function shutdown(reason) {\n  if (closeStarted) return closeStarted;\n  closing = true;\n  capturedShutdownResolve();\n  capturedAppendFileSync(capturedFixtureRoot + \'/requests.jsonl\', JSON.stringify({kind:\'actual_native_shutdown_entered\',reason}) + \'\\n\');')
    elif variant == 'extras':
        for signature in ['function closeFromCommand(id)', 'async function shutdown(reason)']:
            anchor = signature + ' {\n  if (closeStarted) return closeStarted;\n  closing = true;'
            source = replace_once(source, anchor, anchor + '\n  capturedShutdownResolve();')
    source = ("import { appendFileSync as capturedAppendFileSync } from 'node:fs';\n"
              "const capturedFixtureRoot = fileURLToPath(new URL('.', import.meta.url)).replace(/\\/$/, '');\n"
              "let hostDialogTriggered = false;\nlet heldCommandOccurrence = 0;\n"
              "let capturedShutdownResolve;\n"
              "const capturedShutdown = new Promise(resolve => { capturedShutdownResolve = resolve; });\n" + source)
    body = source.encode('utf-8')
    return body, dict(variant=variant, production_sha256=sha(original), derived_sha256=sha(body),
                      unchanged_siblings=metadata['unchanged_siblings'],
                      hooks={name: metadata['hook_sha256'][name] for name in hooks},
                      hook_transform='physical page/session resolved through current tab owner',
                      authority='Unmodified current owner enrollment, staging ACK and kernel boundaries; controlled replay is not live discovery.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repository', required=True, type=Path)
    parser.add_argument('--variant', required=True)
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    body, receipt = derive(args.repository, args.variant)
    with (args.output / 'driver.mjs').open('xb') as target:
        target.write(body)
    with (args.output / 'driver-provenance.json').open('x') as target:
        target.write(json.dumps(receipt, sort_keys=True) + '\n')


if __name__ == '__main__':
    main()

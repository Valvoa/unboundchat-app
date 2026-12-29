# SPDX-License-Identifier: MIT
"""Build a self-contained local HTML asset without npm or dependency resolution."""
import base64
import hashlib
import html as html_escape
import json
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[2]
VENDOR = ROOT / 'third_party/novnc'
modules = {}
pattern = re.compile(r'''((?:from\s+|import\s*)["'])(\.[^"']+)(["'])''')
for file in sorted(VENDOR.rglob('*.js')):
    path = file.relative_to(VENDOR).as_posix()
    def replace(match):
        target = (file.parent / match[2]).resolve().relative_to(VENDOR).as_posix()
        return match[1] + 'novnc/' + target + match[3]
    source = pattern.sub(replace, file.read_text())
    modules['novnc/' + path] = 'data:text/javascript;base64,' + base64.b64encode(source.encode()).decode()
host = (ROOT / 'tool/desktop_viewer/host.js').read_text()
nonce = hashlib.sha256(host.encode()).hexdigest()
html = '''<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; connect-src 'none'; img-src data: blob:; style-src 'unsafe-inline'; script-src 'nonce-NONCE' data:; worker-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none'">
<style>html,body,#screen{margin:0;width:100%;height:100%;overflow:hidden;background:transparent}canvas{outline:none}</style>
<script nonce="NONCE">for(const k of ['debug','log','info','warn','error'])console[k]=()=>{};</script>
<script nonce="NONCE" type="importmap">IMPORTMAP</script>
</head><body><div id="screen"></div><input id="keyboard" type="password" autocomplete="off" autocorrect="off" autocapitalize="off" spellcheck="false" tabindex="-1" style="position:fixed;opacity:0;width:1px;height:1px;left:0;bottom:0"><script nonce="NONCE" type="module">HOST</script></body></html>
'''.replace('NONCE', nonce).replace('IMPORTMAP', json.dumps({'imports': modules}, separators=(',', ':'))).replace('HOST', host)
notices = '\n\n'.join((ROOT / path).read_text() for path in [
    'tool/oss_export/novnc-1.7.0-LICENSE.txt',
    'tool/oss_export/pako-LICENSE', 'tool/oss_export/novnc-NOTICES.txt'])
html = html.replace('</body>', '<template id="licenses">' + html_escape.escape(notices) + '</template></body>')
output = ROOT / 'assets/agent_code/desktop_viewer.html' 
output.write_text(html)
print(f'Bundled {len(modules)} local modules: {len(html.encode())} bytes.')

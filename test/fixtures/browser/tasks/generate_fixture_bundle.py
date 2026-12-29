# SPDX-License-Identifier: MIT
"""Keep Android's compiled fixture copy byte-for-byte equal to the HTML files."""
from pathlib import Path
import json

root = Path(__file__).resolve().parents[4]
fixtures = Path(__file__).parent
header = '''// Generated from test/fixtures/browser/tasks/*.html.
// Run python3 test/fixtures/browser/tasks/generate_fixture_bundle.py after edits.
// The host contract test rejects drift. Android cannot read checkout files.

/// Shared, offline pages for Linux and the separate Android diagnostic app.
const browserTaskFixtures = <String, String>{
'''
parts = [header]
for path in sorted(fixtures.glob('*.html')):
    source = path.read_text(encoding='utf-8')
    assert "'''" not in source
    parts.append(f"  {json.dumps(path.stem)}: r'''{source}''',\n")
parts.append('};\n')
(root / 'test/helpers/browser_task_fixtures.dart').write_text(''.join(parts), encoding='utf-8')

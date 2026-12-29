# SPDX-License-Identifier: MIT
import json, os, pathlib, urllib.request
root = pathlib.Path('test/fixtures/byoc')
for endpoint in ('server_types', 'pricing', 'locations'):
    rows = []
    page = 1
    while True:
        req = urllib.request.Request('https://api.hetzner.cloud/v1/' + endpoint + '?per_page=50&page=' + str(page), headers={'Authorization': 'Bearer ' + os.environ['HZ']})
        with urllib.request.urlopen(req, timeout=60) as response:
            body = json.load(response)
        if endpoint == 'pricing':
            clean = {'pricing': {key: body['pricing'][key] for key in ('currency', 'vat_rate', 'primary_ips')}}
            break
        rows.extend(body[endpoint])
        if not body.get('meta', {}).get('pagination', {}).get('next_page'):
            clean = {endpoint: rows}
            break
        page += 1
    (root / ('hetzner_' + endpoint + '_2026_10_24.json')).write_text(json.dumps(clean, indent=2) + '\n')
    print(endpoint, 'captured')

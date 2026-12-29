// SPDX-License-Identifier: MIT
/** Shared by the private helper and its detached restart worker. */
export const managedPoolMaintenance = String.raw`
def restart_marker_path():
    import os
    from pathlib import Path
    return Path(os.environ['HERMES_HOME']) / '.unbound-credentials-restart.json'

def write_restart_marker(kind):
    import os, json, uuid
    marker = restart_marker_path()
    marker.parent.mkdir(parents=True, exist_ok=True)
    operation = {'operation_id': uuid.uuid4().hex, 'kind': kind}
    temporary = marker.with_name(marker.name + '.tmp')
    with temporary.open('w', encoding='utf-8') as stream:
        os.chmod(temporary, 0o600)
        json.dump(operation, stream)
        stream.flush(); os.fsync(stream.fileno())
    os.replace(temporary, marker)
    sync_restart_directory()

def sync_restart_directory():
    import os
    if os.name != 'nt':
        fd = os.open(restart_marker_path().parent, os.O_RDONLY)
        try: os.fsync(fd)
        finally: os.close(fd)

def managed_pool_pending():
    from hermes_cli import auth
    return any(sum(row.get('unbound_connector_owned') is True for row in rows) > 1
        for rows in auth._load_auth_store().get('credential_pool', {}).values())
def cleanup_managed_pool():
    from hermes_cli import auth
    count = 0
    for provider, rows in auth._load_auth_store().get('credential_pool', {}).items():
        marked = [r for r in rows if r.get('unbound_connector_owned') is True]
        if len(marked) < 2: continue
        newest = max(marked, key=lambda r: (r.get('unbound_connector_generation', 0), -r.get('priority', 0), r['id']))
        removed = [r['id'] for r in marked if r['id'] != newest['id']]
        # Stock's locked merge preserves independently added/unmarked rows.
        auth.write_credential_pool(provider, [r for r in rows if r['id'] not in removed], removed_ids=removed)
        final = auth.read_credential_pool(provider)
        owned = [r for r in final if r.get('unbound_connector_owned') is True]
        if len(owned) != 1 or owned[0]['id'] != newest['id']:
            raise RuntimeError('credentials_cleanup_unconfirmed')
        count += len(removed)
    return count
`;

/** Runs in stock Hermes' Python environment, never edits or vendors Hermes.
 * The private pipe is a machine API: all upstream print/log output is discarded.
 * Source callbacks/response objects avoid parsing translated/ANSI CLI output.
 */
export const credentialsHelper = managedPoolMaintenance + String.raw`
import sys, os, json, time, logging, threading, re
routing_environment = dict(os.environ)
wire = sys.stdout
class Sink:
    def write(self, value): return len(value)
    def flush(self): pass
sys.stdout = Sink()
sys.stderr = Sink()
logging.disable(logging.CRITICAL)
os.umask(0o077)
def emit(value):
    wire.write(json.dumps(value, separators=(',', ':')) + '\n')
    wire.flush()
def main():
    global helper_command, stock_code_expired
    request = json.loads(sys.stdin.readline(16384))
    helper_command = request.get('command')
    deadline = time.monotonic() + 600
    timer = threading.Timer(600, lambda: os._exit(124))
    timer.daemon = True
    timer.start()
    from hermes_cli import auth as auth
    from hermes_cli import auth_commands as commands
    from hermes_cli.auth_error_copy import is_device_code_expired as stock_code_expired
    from hermes_cli.config import read_raw_config_readonly, load_env
    from agent.credential_pool import CredentialPool
    from types import SimpleNamespace
    from dataclasses import replace
    remote = {'nous', 'openai-codex', 'xai-oauth', 'minimax-oauth'}
    oauth = remote | {'anthropic', 'qwen-oauth', 'copilot', 'openrouter'}
    def providers():
        result = []
        skipped = 0
        for name in sorted(set(auth.PROVIDER_REGISTRY) | {'openrouter'}):
            # Stock includes dotted aliases (router.com); the frozen wire uses
            # canonical provider IDs. Keep router and the other valid aliases.
            if not re.fullmatch(r'[a-z][a-z0-9-]{0,63}', name):
                skipped += 1
                continue
            entry = auth.PROVIDER_REGISTRY.get(name)
            types = []
            if name == 'openrouter' or entry.auth_type == 'api_key': types.append('api_key')
            if name in oauth: types.append('oauth')
            result.append({'provider': name, 'auth_types': types, 'remote_oauth': name in remote,
                'oauth_unavailable_code': ('credentials_return_code_required' if name in {'anthropic', 'openrouter'} else 'credentials_external_login_required') if name in oauth - remote else None})
        if skipped: emit({'type': 'diagnostic', 'code': 'credentials_provider_alias_unsupported', 'count': skipped})
        return result
    def credential_revision():
        # Routing/credential changes invalidate proof. Unrelated platform secrets
        # never enter the material; a private HMAC key prevents offline guessing.
        import hashlib, hmac
        names = {'OPENROUTER_API_KEY', 'ANTHROPIC_BASE_URL', 'CUSTOM_BASE_URL',
            'HERMES_INFERENCE_PROVIDER', 'HERMES_CODEX_BASE_URL', 'HERMES_QWEN_BASE_URL',
            'OPENAI_BASE_URL', 'OPENROUTER_BASE_URL', 'AWS_BEARER_TOKEN_BEDROCK',
            'AWS_PROFILE', 'AWS_DEFAULT_PROFILE', 'AWS_REGION', 'AWS_DEFAULT_REGION',
            'AWS_ACCESS_KEY_ID', 'AWS_SECRET_ACCESS_KEY', 'AWS_SESSION_TOKEN',
            'AZURE_FOUNDRY_BASE_URL', 'AZURE_FOUNDRY_API_KEY', 'AZURE_ANTHROPIC_KEY'}
        for entry in auth.PROVIDER_REGISTRY.values(): names.update(entry.api_key_env_vars)
        # Resolve only local registry metadata, never models.dev/network discovery.
        if 'hermes_cli.providers' in sys.modules:
            from hermes_cli.providers import HERMES_OVERLAYS
            names.update(entry.base_url_env_var for entry in HERMES_OVERLAYS.values() if entry.base_url_env_var)
        config = read_raw_config_readonly() or {}
        fields = {'provider', 'default', 'model', 'base_url', 'api_mode', 'openai_runtime',
            'api_key', 'api', 'key_env', 'api_key_env', 'key_cmd', 'auth_mode', 'entra',
            'tenant_id', 'client_id', 'scope', 'name', 'provider_key', 'aliases',
            'extra_headers', 'models'}
        def routing_block(value):
            if isinstance(value, list): return [routing_block(v) for v in value]
            if not isinstance(value, dict): return value
            return {k: v for k, v in value.items() if k in fields}
        routing = {k: routing_block(config[k]) for k in ('model', 'custom_providers') if k in config}
        if isinstance(config.get('providers'), dict):
            routing['providers'] = {k: routing_block(v) for k, v in config['providers'].items()}
        def references(value):
            if isinstance(value, dict):
                for k, v in value.items():
                    if k in {'key_env', 'api_key_env'} and isinstance(v, str): names.add(v)
                    references(v)
            elif isinstance(value, list):
                for item in value: references(item)
            elif isinstance(value, str):
                for match in re.finditer(r'\$\{([A-Za-z_][A-Za-z0-9_]*)\}|%([A-Za-z_][A-Za-z0-9_]*)%', value):
                    names.add(match.group(1) or match.group(2))
        references(routing)
        aliases = set((routing.get('providers') or {}).keys())
        model = routing.get('model')
        if isinstance(model, dict) and isinstance(model.get('provider'), str): aliases.add(model['provider'])
        for block in routing.get('custom_providers') or []:
            if isinstance(block, dict):
                aliases.update(v for k, v in block.items() if k in {'name', 'provider_key'} and isinstance(v, str))
                aliases.update(v for v in block.get('aliases', []) if isinstance(v, str))
        names.update(re.sub(r'[^A-Z0-9]', '_', name.upper()) + '_API_KEY' for name in aliases)
        store = auth._load_auth_store()
        observations = {'last_status', 'last_status_at', 'last_error_code',
            'last_error_reason', 'last_error_message', 'last_error_reset_at',
            'status_cleared_at', 'request_count', 'model_cooldowns', 'last_used', 'last_used_at'}
        dotenv = load_env() or {}
        material = {'routing_config': routing,
            'routing_environment': {n: routing_environment[n] for n in sorted(names) if n in routing_environment},
            'routing_dotenv': {n: dotenv[n] for n in sorted(names) if n in dotenv},
            'pool': {p: [{k: v for k, v in row.items() if k not in observations}
                for row in rows] for p, rows in store.get('credential_pool', {}).items()},
            'providers': store.get('providers', {}), 'suppressed': store.get('suppressed_sources', {}),
            'env': {name: auth._env_secret(name) for name in sorted(names)}}
        key = bytes.fromhex(request['revision_key'])
        return hmac.new(key, json.dumps(material, sort_keys=True, separators=(',', ':')).encode(), hashlib.sha256).hexdigest()
    command = request['command']
    from gateway.status import get_running_pid
    def cleanup_idle_managed_pool():
        from hermes_cli.gateway import _installed_service_kind
        # An absent PID may be a supervisor between respawns. Only the lifecycle
        # worker can establish its stop barrier before removing old credentials.
        if (restart_marker_path().exists() or get_running_pid(cleanup_stale=False)
                or _installed_service_kind() is not None):
            return 0
        return cleanup_managed_pool()
    # Only startup recovery and mutations may erase interrupted additions.
    # A restart marker must survive cleanup even when no duplicate rows remain.
    if command == 'cleanup':
        cleaned = cleanup_idle_managed_pool()
        if cleaned: emit({'type': 'diagnostic', 'code': 'credentials_pool_cleanup_ok', 'count': cleaned})
        emit({'type': 'cleanup', 'pending': managed_pool_pending() or restart_marker_path().exists()}); return
    if command == 'status' and restart_marker_path().exists():
        raise ValueError('credentials_restart_failed')
    if command in {'restart_plan', 'restart'}:
        from hermes_cli import gateway as gateway
        from gateway.status import get_running_pid, read_runtime_status
        # Stock d923a5eb gateway._installed_service_kind_for uses the unit/plist
        # paths for this HERMES_HOME; _service_call keeps stock scope selection.
        kind = gateway._installed_service_kind()
        previous = get_running_pid(cleanup_stale=False)
        resuming = restart_marker_path().exists()
        if resuming:
            kind = json.loads(restart_marker_path().read_text())['kind']
            if kind == 'manual': kind = None
        if not resuming and kind is None and previous:
            # Stock _cmd_restart also detects custom systemd/launchd supervisors
            # through the gateway control socket (including one-click installs).
            from hermes_cli.gateway_supervised_restart import gateway_declares_external_supervisor
            if gateway_declares_external_supervisor(previous): kind = 'external'
            else:
                # Hermes v1.1.0 moved this guard out of hermes_cli.gateway. With
                # neither name the lookup fails: never plan without the guard.
                try: from hermes_cli.gateway_supervised_restart import refuse_restart_of_service_managed_gateway as refuse
                except ImportError: refuse = gateway._refuse_restart_of_service_managed_gateway
                refuse(previous)
        import subprocess, shutil
        scoped = False
        if kind is None and sys.platform == 'linux':
            from hermes_cli.main_dashboard import _get_pid_cgroup_path
            cgroup = _get_pid_cgroup_path(os.getpid()) or ''
            if cgroup.endswith('.service'):
                # setsid alone does not escape systemd KillMode=control-group.
                # A user scope moves the replacement out of the connector unit.
                if not shutil.which('systemd-run'): raise ValueError('credentials_restart_scope_unavailable')
                check = subprocess.run(['systemctl', '--user', 'show-environment'],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
                if check.returncode != 0: raise ValueError('credentials_restart_scope_unavailable')
                scoped = True
        if command == 'restart_plan':
            emit({'type': 'restart_plan', 'kind': kind, 'scoped': scoped}); return
        if kind != request['kind'] or scoped != request['scoped']: raise ValueError('credentials_restart_path_changed')
        from pathlib import Path
        log_path = Path(os.environ['HERMES_HOME']) / 'logs' / 'unbound-credentials-restart.log'
        log_path.parent.mkdir(parents=True, exist_ok=True)
        # The worker owns a new session and process group. No connector pipe,
        # timeout or shutdown signal owns the replacement gateway's lifetime.
        worker = ${JSON.stringify(managedPoolMaintenance)} + r"""
import os, sys, subprocess, logging, time, contextlib, json
logging.disable(logging.CRITICAL)
os.umask(0o077)
log = open(sys.argv[1], 'w', encoding='utf-8')
os.chmod(sys.argv[1], 0o600)
def record(code):
    log.write(code + '\n'); log.flush()
record('credentials_restart_started')
needs_cleanup = sys.argv[6] == '1'
kind = sys.argv[2]
marker = restart_marker_path()
def lifecycle(verb):
    if kind != 'manual':
        from hermes_cli.gateway import _service_call
        with open(os.devnull, 'w') as sink, contextlib.redirect_stdout(sink), contextlib.redirect_stderr(sink):
            _service_call(kind, verb, False)
    elif verb == 'stop':
        stopped = subprocess.run([sys.argv[3], '--profile', sys.argv[4], 'gateway', 'stop'],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
        if stopped.returncode != 0: raise RuntimeError('credentials_cleanup_writer_live')
    else:
        # Stock's manual restart starts a foreground replacement. Its lifetime
        # belongs to this detached session; no pipe or command deadline owns it.
        subprocess.Popen([sys.argv[3], '--profile', sys.argv[4], 'gateway', 'restart'],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, close_fds=True)
def confirm_running():
    from gateway.status import get_running_pid, read_runtime_status
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        pid = get_running_pid(cleanup_stale=False)
        state = read_runtime_status() or {}
        if pid and state.get('pid') == pid and state.get('gateway_state') == 'running': return
        time.sleep(0.1)
    raise RuntimeError('credentials_restart_failed')
try:
    if kind == 'external':
        # Stock only offers drain-and-respawn for unknown supervisors. It cannot
        # hold their replacement stopped, so never delete behind a live writer.
        if needs_cleanup:
            record('credentials_cleanup_external_supervisor_blocked')
            raise RuntimeError('credentials_cleanup_external_supervisor_blocked')
        from hermes_cli.gateway_supervised_restart import restart_externally_supervised_gateway
        with open(os.devnull, 'w') as sink, contextlib.redirect_stdout(sink), contextlib.redirect_stderr(sink):
            restart_externally_supervised_gateway(int(sys.argv[5]))
    elif needs_cleanup or marker.exists() or int(sys.argv[5]) > 0:
        from gateway.status import get_running_pid
        if not marker.exists(): write_restart_marker(kind)
        operation = json.loads(marker.read_text())['operation_id']
        # Code/count exports carry a bounded reference to the durable UUID.
        record('credentials_restart_operation=' + str(int(operation[:7], 16) + 1))
        # Record the obligation BEFORE stopping. Even a failed/partial stop or
        # cleanup must attempt start, while hard crashes leave durable recovery.
        cleanup_ok = False
        try:
            if needs_cleanup or get_running_pid(cleanup_stale=False):
                # Canonical supervisors must be disabled even between respawns.
                # Stock manual stop refuses an already-absent gateway.
                if kind != 'manual' or get_running_pid(cleanup_stale=False): lifecycle('stop')
                if get_running_pid(cleanup_stale=False): raise RuntimeError('credentials_cleanup_writer_live')
                cleanup_managed_pool()
            cleanup_ok = True
        except BaseException:
            record('credentials_pool_cleanup_failed')
            raise
        finally:
            lifecycle('start')
            confirm_running()
            if cleanup_ok:
                marker.unlink()
                sync_restart_directory()
    else:
        lifecycle('restart')
    record('credentials_restart_ok')
except BaseException:
    record('credentials_restart_failed')
    raise SystemExit(1)
finally:
    log.close()

"""
        args = [str(log_path), kind or 'manual', request['hermes'], request['profile'], str(previous or 0), '1' if managed_pool_pending() else '0']
        if os.environ.get('UNBOUND_CREDENTIALS_MANAGED_RUNTIME') == '1':
            # sys.executable alone loses PM's dependency activation in a new
            # process. Stock composes the same installation-bound bootstrap.
            from hermes_cli._launchers import runtime_command
            argv = runtime_command(Path(auth.__file__).resolve().parent.parent, args, code=worker)
        else:
            argv = [sys.executable, '-u', '-c', worker, *args]
        if scoped: argv = ['systemd-run', '--user', '--scope', '--collect', '--quiet', '--'] + argv
        if log_path.exists(): log_path.unlink()
        subprocess.Popen(argv,
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True, close_fds=True)
        until = time.monotonic() + request['wait_ms'] / 1000
        operation_reported = False
        while time.monotonic() < until:
            pid = get_running_pid(cleanup_stale=False)
            state = read_runtime_status() or {}
            if log_path.exists():
                codes = log_path.read_text().splitlines()
                for line in codes:
                    match = re.fullmatch(r'credentials_restart_operation=([1-9][0-9]{0,8})', line)
                    if match and not operation_reported and int(match.group(1)) <= 268435456:
                        emit({'type': 'diagnostic', 'code': 'credentials_restart_operation', 'count': int(match.group(1))})
                        operation_reported = True
                if 'credentials_restart_failed' in codes:
                    for code in ('credentials_pool_cleanup_failed', 'credentials_cleanup_external_supervisor_blocked'):
                        if code in codes: emit({'type': 'diagnostic', 'code': code, 'count': 1})
                    emit({'type': 'failed', 'code': 'credentials_restart_failed'}); return
            # Recovery can find the replacement already running after a crash.
            if pid and (pid != previous or resuming) and state.get('pid') == pid and state.get('gateway_state') == 'running':
                # The worker may be foreground-running a manual replacement. A
                # changed PID alone is insufficient: confirm durable cleanup.
                if managed_pool_pending() or restart_marker_path().exists():
                    time.sleep(0.1); continue
                emit({'type': 'restart_result', 'state': 'ok'}); return
            time.sleep(0.1)
        emit({'type': 'failed', 'code': 'credentials_timed_out'}); return
    if command == 'providers':
        emit({'command': command, 'providers': providers()}); return
    if command == 'status':
        store = auth._load_auth_store()
        pool = store.get('credential_pool', {})
        known = {r['provider'] for r in providers()}
        configured = {}
        def remember(p, kind):
            if p in known and (p not in configured or kind == 'oauth'): configured[p] = kind
        # d923a5eb PooledCredential.from_dict defaults missing auth_type to api_key.
        # auth_commands._OAUTH_ADD_SPECS stores OpenRouter PKCE as an api_key
        # with source manual:openrouter_pkce. Presence is not pool selection.
        for p, rows in pool.items():
            for row in rows:
                kind = row.get('auth_type', 'api_key')
                if p == 'openrouter' and row.get('source') == 'manual:openrouter_pkce': kind = 'oauth'
                if kind in {'api_key', 'oauth'}: remember(p, kind)
        # Read only local state; status must not refresh tokens or fetch account data.
        for p, state in store.get('providers', {}).items():
            if isinstance(state, dict) and any(state.get(k) for k in ('access_token', 'api_key', 'tokens')):
                kind = state.get('auth_type')
                if kind not in {'api_key', 'oauth'}:
                    kind = 'oauth' if p in remote | {'qwen-oauth'} else 'api_key'
                if p == 'openrouter' and state.get('source') == 'manual:openrouter_pkce': kind = 'oauth'
                remember(p, kind)
        suppressed = store.get('suppressed_sources', {})
        for p, entry in auth.PROVIDER_REGISTRY.items():
            if any(auth._env_secret(name) and ('env:' + name) not in suppressed.get(p, []) for name in entry.api_key_env_vars): remember(p, 'api_key')
        if auth._env_secret('OPENROUTER_API_KEY') and 'env:OPENROUTER_API_KEY' not in suppressed.get('openrouter', []): remember('openrouter', 'api_key')
        config = read_raw_config_readonly() or {}
        model = config.get('model', {})
        def safe(value):
            return value if isinstance(value, str) and not re.search(r'\$|%[^%]*%', value) else None
        emit({'command': command, 'providers': [{'provider': p, 'auth': configured[p]} for p in sorted(configured)],
            'default_provider': safe(model.get('provider')) if isinstance(model, dict) else None,
            'default_model': safe(model.get('default') or model.get('model')) if isinstance(model, dict) else None,
            'credential_revision': credential_revision()}); return
    if command == 'verify':
        # Stock's route probe makes one bounded inference, without an agent,
        # SessionDB, gateway conversation or CLI transcript. Capture its actual
        # response: the probe's own empty-string result only proves routing.
        from hermes_cli.runtime_provider import resolve_runtime_provider
        from hermes_cli.web_routers.config_env import _probe_transport_route
        import asyncio, httpx
        config = read_raw_config_readonly() or {}
        configured = config.get('model', {})
        provider, model = configured.get('provider'), configured.get('default')
        if not isinstance(provider, str) or not isinstance(model, str) or not model:
            raise ValueError('credentials_model_required')
        revision = credential_revision()
        state = 'unknown'
        def answered(body):
            if not isinstance(body, dict): return False
            choices = body.get('choices') or []
            content = choices[0].get('message', {}).get('content') if choices and isinstance(choices[0], dict) else None
            if isinstance(content, str) and content.strip(): return True
            def text_answer(item):
                return isinstance(item, dict) and isinstance(item.get('text'), str) and bool(item['text'].strip())
            for key in ('content', 'output'):
                items = body.get(key)
                if not isinstance(items, list): continue
                for item in items:
                    if text_answer(item): return True
                    if isinstance(item, dict) and isinstance(item.get('content'), list):
                        if any(text_answer(c) for c in item['content']): return True
            return False
        def classify(status, body):
            if 200 <= status < 300: return 'verified' if answered(body) else 'unknown'
            if status in {401, 403}: return 'auth_failed'
            # Inspect private provider errors only to classify; never emit prose.
            error = body.get('error', {}) if isinstance(body, dict) else {}
            if isinstance(error, str): error = {'message': error}
            detail = str(error.get('code', '')) + ' ' + str(error.get('message', '')) if isinstance(error, dict) else ''
            detail = detail.lower()
            if status == 402 or any(word in detail for word in ('insufficient credit', 'insufficient_quota', 'insufficient balance')): return 'no_credit'
            if status == 404 or any(word in detail for word in ('model_not_found', 'model not allowed', 'model is not available')): return 'model_unavailable'
            if status == 429: return 'rate_limited'
            if status >= 500: return 'provider_outage'
            return 'unknown'
        try:
            runtime = resolve_runtime_provider(requested=provider, target_model=model)
            # Never silently verify a different provider or stock fallback.
            if runtime.get('provider') != provider: raise ValueError('credentials_verify_route_mismatch')
            revision = credential_revision()
            mode = runtime.get('api_mode')
            if mode not in {'chat_completions', 'anthropic_messages', 'codex_responses'}: raise ValueError('credentials_verify_mode_unsupported')
            base = runtime['base_url'].rstrip('/')
            secret = runtime['api_key']
            if callable(secret): secret = secret()
            headers = {'Authorization': 'Bearer ' + secret}
            class Capture:
                def __init__(self, client): self.client = client; self.calls = 0
                async def post(self, url, *, json, headers):
                    self.calls += 1
                    if self.calls != 1: raise ValueError('credentials_verify_repeat_refused')
                    # The stock Responses probe has no persistence flag; pin it
                    # off at the transport boundary, as stock's aux adapter does.
                    if mode == 'codex_responses': json['store'] = False
                    nonlocal state
                    try: response = await self.client.post(url, json=json, headers=headers)
                    except httpx.TimeoutException:
                        state = 'unknown'; raise
                    except httpx.RequestError:
                        state = 'provider_outage'; raise
                    try: body = response.json()
                    except ValueError: body = None
                    state = classify(response.status_code, body)
                    return response
            async def verify():
                async with httpx.AsyncClient(timeout=10, follow_redirects=False) as client:
                    # Imports, route resolution and client construction precede
                    # the parent's inference budget; no provider I/O has begun.
                    emit({'type': 'ready'})
                    await asyncio.wait_for(_probe_transport_route(Capture(client), base, mode, model, headers), 10.5)
            asyncio.run(verify())
        except (httpx.TimeoutException, asyncio.TimeoutError):
            state = 'unknown'
        except httpx.RequestError:
            state = 'provider_outage'
        except BaseException as error:
            # Runtime resolution errors are private too. Refusal to resolve
            # authentication is distinct from a failed network request.
            status = getattr(error, 'status_code', None)
            state = classify(status, {}) if isinstance(status, int) else 'unknown'
        emit({'command': 'verify', 'state': state, 'provider': provider, 'model': model, 'credential_revision': revision}); return
    provider = request['provider']
    if command == 'default_model':
        from hermes_cli.models import get_default_model_for_provider
        emit({'type': 'default_model', 'model': get_default_model_for_provider(provider)}); return
    if command == 'set_default':
        from hermes_cli.config import load_config, save_config
        from hermes_cli.route_identity import drop_stale_model_route
        config = load_config()
        model = config.get('model')
        model = dict(model) if isinstance(model, dict) else {}
        config['model'] = model
        if model.get('provider') != provider:
            # Match stock's provider switch routing cleanup, but save the exact
            # provider/model pair through one atomic stock config replacement.
            drop_stale_model_route(model, provider, config)
        model.update(provider=provider, default=request['model'])
        save_config(config)
        saved = (read_raw_config_readonly() or {}).get('model', {})
        if saved.get('provider') != provider or saved.get('default') != request['model']:
            raise RuntimeError('credentials_default_unconfirmed')
        emit({'type': 'ok'}); return
    if command == 'remove':
        # Stock 'auth logout' refuses OpenRouter, which is not in its registry.
        # Call the function logout itself uses: one locked, atomic replacement.
        if provider != 'openrouter': raise ValueError('unsupported')
        auth.clear_provider_auth(provider)
        store = auth._load_auth_store()
        if any(provider in (store.get(place) or {}) for place in ('credential_pool', 'providers')):
            raise RuntimeError('credentials_remove_unconfirmed')
        emit({'type': 'ok'}); return
    if command == 'set_api_key':
        # Reuse stock's bounded, pre-save credential probe. Do not invent a
        # provider endpoint, infer rejection from CLI prose, or test inference.
        from hermes_cli.web_routers.config_env import validate_provider_credential, _CREDENTIAL_PROBES
        from hermes_cli.web_models import EnvVarUpdate
        from hermes_cli import web_server
        from starlette.requests import Request
        import asyncio
        names = ('OPENROUTER_API_KEY',) if provider == 'openrouter' else auth.PROVIDER_REGISTRY[provider].api_key_env_vars
        probe = next((name for name in names if name in _CREDENTIAL_PROBES), None)
        if probe:
            import httpx
            statuses = []
            original_client = httpx.AsyncClient
            class ProbeClient(original_client):
                async def get(self, *args, **kwargs):
                    response = await super().get(*args, **kwargs)
                    statuses.append(response.status_code)
                    return response
            # This helper is already authorized over its private stdin pipe.
            # The in-process stock route still checks its own ephemeral token;
            # no dashboard is started and no token leaves this process.
            # Hermes v1.1.0 also reads the method and URL in that check, so name
            # the stock route exactly as its own POST would.
            local = Request({'type': 'http', 'method': 'POST', 'path': '/api/providers/validate', 'query_string': b'',
                'app': SimpleNamespace(state=SimpleNamespace(auth_required=False)),
                'headers': [(b'authorization', ('Bearer ' + web_server._SESSION_TOKEN).encode())]})
            async def validate():
                return await asyncio.wait_for(validate_provider_credential(EnvVarUpdate(key=probe, value=request['key']), local), 10.5)
            try:
                httpx.AsyncClient = ProbeClient
                verdict = asyncio.run(validate())
            except asyncio.TimeoutError:
                raise ValueError('credentials_timed_out')
            finally:
                httpx.AsyncClient = original_client
            if not verdict['reachable']: raise ValueError('credentials_timed_out')
            if not verdict['ok']:
                # Stock also returns ok:false for HTTP 5xx. Only an actual
                # authentication refusal proves that a key was rejected.
                if statuses and statuses[-1] in {401, 403}: raise ValueError('credentials_key_rejected')
                raise ValueError('credentials_validation_failed')
        add = CredentialPool.add_entry
        def replace_managed(self, entry):
            entry = replace(entry, extra={**entry.extra, 'unbound_connector_owned': True,
                'unbound_connector_generation': max(time.time_ns(),
                    max((old.extra.get('unbound_connector_generation', 0) for old in self.entries()), default=0) + 1)})
            persist = self._persist
            def persist_preferred(**kwargs):
                # Stock add_entry appends and overwrites priority. Arrange the
                # requested priority BEFORE its first durable write, not later
                # in auth_add_command's separate move_entry operation.
                ordered = [entry] + [old for old in self.entries() if old.id != entry.id]
                self._entries = [replace(old, priority=i) for i, old in enumerate(ordered)]
                return persist(**kwargs)
            self._persist = persist_preferred
            try:
                saved = add(self, entry)
            finally:
                self._persist = persist
            durable = next((row for row in auth.read_credential_pool(self.provider) if row.get('id') == saved.id), None)
            if (durable is None or durable.get('unbound_connector_owned') is not True
                    or durable.get('unbound_connector_generation') != entry.extra['unbound_connector_generation']
                    or durable.get('priority') != 0):
                raise RuntimeError('credentials_replacement_unconfirmed')
            # Never erase a working credential before the new preferred row is
            # durable. A live gateway is drained by the existing restart owner.
            cleanup_idle_managed_pool()
            return saved
        CredentialPool.add_entry = replace_managed
        commands.auth_add_command(SimpleNamespace(provider=provider, auth_type='api-key', api_key=request['key'], label='unbound', priority=0))
        request['key'] = ''
        emit({'type': 'ok'}); return
    # No ambient browser, shared-profile import, local callback listener or pasted code.
    if provider not in remote: raise ValueError('unsupported')
    committed = False
    unsuppress = commands._unsuppress_provider_sources
    commands._unsuppress_provider_sources = lambda p: None
    def gate():
        nonlocal committed
        if not committed:
            emit({'type': 'authorized'})
            if json.loads(sys.stdin.readline(128)) != {'commit': True}: raise ValueError('cancelled')
            committed = True
            unsuppress(provider)
    add = CredentialPool.add_entry
    def guarded_add(self, entry):
        gate(); return add(self, entry)
    CredentialPool.add_entry = guarded_add
    persist = auth.persist_nous_credentials
    def guarded_nous(*args, **kwargs):
        gate(); return persist(*args, **kwargs)
    auth.persist_nous_credentials = guarded_nous
    save_minimax = auth._minimax_save_auth_state
    def guarded_minimax(*args, **kwargs):
        gate(); return save_minimax(*args, **kwargs)
    auth._minimax_save_auth_state = guarded_minimax
    def challenge(url, code, ttl):
        nonlocal timer
        if float(ttl) <= 0: raise ValueError('expired')
        timer.cancel()
        timer = threading.Timer(max(0.001, min(deadline - time.monotonic(), int(ttl))), lambda: os._exit(124))
        timer.daemon = True
        timer.start()
        emit({'type': 'challenge', 'verification_uri': str(url), 'user_code': str(code), 'expires_in': min(600, max(1, int(ttl)))})
    auth._print_device_code_instructions = lambda *args, **kwargs: None
    if provider == 'nous':
        original = auth._request_device_code
        def capture(*args, **kwargs):
            value = original(*args, **kwargs)
            challenge(value['verification_uri_complete'], value['user_code'], value['expires_in']); return value
        auth._request_device_code = capture
        commands._add_nous_oauth_credential = lambda args, p: auth.persist_nous_credentials(auth._nous_device_code_login(open_browser=False), label='unbound')
    elif provider == 'openai-codex':
        from hermes_cli import auth_codex
        original = auth_codex._codex_request_device_code
        def capture(*args, **kwargs):
            value = original(*args, **kwargs)
            # Stock Codex poll has a fixed 15-minute deadline; connector caps it at ten.
            challenge('https://auth.openai.com/codex/device', value['user_code'], 600); return value
        auth_codex._codex_request_device_code = capture
        commands._OAUTH_ADD_SPECS[provider] = replace(
            commands._OAUTH_ADD_SPECS[provider], login=lambda args: auth._codex_device_code_login())
    elif provider == 'xai-oauth':
        from hermes_cli import auth_xai
        original = auth_xai._xai_oauth_request_device_code
        def capture(*args, **kwargs):
            value = original(*args, **kwargs)
            challenge(value.get('verification_uri_complete') or value['verification_uri'], value['user_code'], value['expires_in']); return value
        auth_xai._xai_oauth_request_device_code = capture
    elif provider == 'minimax-oauth':
        original = auth._minimax_request_user_code
        def capture(*args, **kwargs):
            value = original(*args, **kwargs)
            from hermes_cli.auth_minimax import _minimax_resolve_token_expiry_unix
            from datetime import datetime, timezone
            expiry = _minimax_resolve_token_expiry_unix(int(value['expired_in']), now=datetime.now(timezone.utc))
            challenge(value['verification_uri'], value['user_code'], expiry - time.time()); return value
        auth._minimax_request_user_code = capture
    commands.auth_add_command(SimpleNamespace(provider=provider, auth_type='oauth', no_browser=True, label='unbound', priority=0, timeout=10))
    emit({'type': 'ok'})
try:
    main()
except BaseException as error:
    allowed = {'credentials_restart_failed', 'credentials_model_required', 'credentials_restart_scope_unavailable', 'credentials_restart_path_changed', 'credentials_key_rejected', 'credentials_timed_out', 'credentials_validation_failed'}
    code = str(error) if isinstance(error, ValueError) and str(error) in allowed else 'credentials_hermes_failed'
    if globals().get('helper_command') == 'oauth_start':
        # Stock AuthError.code is structured; never inspect its private message.
        classify = globals().get('stock_code_expired')
        cause, expired = error, isinstance(error, ValueError) and str(error) == 'expired'
        # auth_add_command wraps AuthError in SystemExit but retains __cause__.
        for _ in range(8):
            if cause is None: break
            expired = expired or bool(classify and classify(cause))
            cause = cause.__cause__
        code = 'credentials_oauth_expired' if expired else 'credentials_oauth_failed'
    emit({'type': 'failed', 'code': code})
    sys.exit(1)
`;

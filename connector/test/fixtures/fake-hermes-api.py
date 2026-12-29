# SPDX-License-Identifier: MIT
# Local-only stock API double. Boundary names/shapes match the captured v0.22.2
# source fixtures; the real adapter runs unchanged, with no network or real home.
import sys, types, json, os, time
from pathlib import Path
from types import SimpleNamespace
from dataclasses import dataclass
hermes_cli = types.ModuleType('hermes_cli')
auth = types.ModuleType('hermes_cli.auth')
commands = types.ModuleType('hermes_cli.auth_commands')
config = types.ModuleType('hermes_cli.config')
error_copy = types.ModuleType('hermes_cli.auth_error_copy')
error_copy.is_device_code_expired = lambda error: getattr(error, 'code', None) in {'device_code_timeout', 'timeout'} or getattr(error, 'oauth_error_code', '') == 'expired_token'
sys.modules[error_copy.__name__] = error_copy
models = types.ModuleType('hermes_cli.models')
web_server = types.ModuleType('hermes_cli.web_server')
web_server._SESSION_TOKEN = 'local-test-only'
web_routers = types.ModuleType('hermes_cli.web_routers')
config_env = types.ModuleType('hermes_cli.web_routers.config_env')
web_models = types.ModuleType('hermes_cli.web_models')
web_models.EnvVarUpdate = SimpleNamespace
starlette = types.ModuleType('starlette')
requests_mod = types.ModuleType('starlette.requests')
# Like Starlette, each attribute reads its scope field and raises KeyError when
# the field is missing. Never fill in a default here.
class FakeRequest:
    def __init__(self, scope): self.scope = scope
    @property
    def app(self): return self.scope['app']
    @property
    def method(self): return self.scope['method']
    @property
    def url(self): return SimpleNamespace(path=self.scope['path'])
    @property
    def headers(self): return {name.decode(): value.decode() for name, value in self.scope['headers']}
requests_mod.Request = FakeRequest
def require_token(request):
    # Hermes v1.1.0 first compares method and path with its plugin activation
    # route. v0.22.x reads neither.
    if os.environ.get('CREDENTIALS_TEST_TOKEN_CHECK', 'old') == 'new':
        route = [request.method, request.url.path]
        (Path(os.environ['HERMES_HOME']) / 'checked-route.json').write_text(json.dumps(route))
    expected = os.environ.get('CREDENTIALS_TEST_SESSION_TOKEN', web_server._SESSION_TOKEN)
    if request.app.state.auth_required or request.headers.get('authorization') != 'Bearer ' + expected:
        raise RuntimeError('PRIVATE-UNAUTHORIZED')
config_env._CREDENTIAL_PROBES = {'OPENROUTER_API_KEY': ('stock-test-only', 'bearer')}
async def validate_provider_credential(body, request):
    require_token(request)
    outcome = os.environ.get('CREDENTIALS_TEST_VALIDATION', 'ok')
    if outcome == 'timeout':
        import asyncio
        raise asyncio.TimeoutError()
    import httpx
    async with httpx.AsyncClient() as client:
        await client.get('https://example.test/stock-probe')
    return {'ok': outcome == 'ok', 'reachable': outcome != 'offline', 'message': 'PRIVATE-UPSTREAM-TEXT'}
config_env.validate_provider_credential = validate_provider_credential
for module in [web_server, web_routers, config_env, web_models, starlette, requests_mod]: sys.modules[module.__name__] = module
hermes_cli.web_server = web_server
httpx_mod = types.ModuleType('httpx')
class FakeAsyncClient:
    async def __aenter__(self): return self
    async def __aexit__(self, *args): pass
    async def get(self, *args, **kwargs):
        return SimpleNamespace(status_code={'rejected': 401, 'forbidden': 403, 'server': 503}.get(os.environ.get('CREDENTIALS_TEST_VALIDATION'), 200))
httpx_mod.AsyncClient = FakeAsyncClient
sys.modules['httpx'] = httpx_mod
models.get_default_model_for_provider = lambda p: 'stock/default-' + p
agent = types.ModuleType('agent')
pool_mod = types.ModuleType('agent.credential_pool')
codex = types.ModuleType('hermes_cli.auth_codex')
xai = types.ModuleType('hermes_cli.auth_xai')
minimax_module = types.ModuleType('hermes_cli.auth_minimax')
minimax_module._minimax_resolve_token_expiry_unix = lambda raw, now: raw / 1000.0 if raw > int(now.timestamp() * 1000) // 2 else now.timestamp() + max(1, raw)
for module in [hermes_cli, auth, commands, config, models, agent, pool_mod, codex, xai, minimax_module]: sys.modules[module.__name__] = module
hermes_cli.auth = auth
hermes_cli.auth_commands = commands
hermes_cli.auth_codex = codex
hermes_cli.auth_xai = xai
path = Path(os.environ['HERMES_HOME']) / 'auth.json'
def save(value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value))
    path.chmod(0o600)
def load():
    return json.loads(path.read_text()) if path.exists() else {'credential_pool': {}}
class CredentialPool:
    def add_entry(self, entry):
        value = load()
        value['credential_pool']['fake'] = [entry]
        save(value)
        # Hostile stock output must never be forwarded or logged.
        print('FAKE-PRIVATE-TOKEN')
        return entry
pool_mod.CredentialPool = CredentialPool
auth._env_secret = lambda name: False
auth.PROVIDER_REGISTRY = {p: SimpleNamespace(api_key_env_vars=(), auth_type='api_key' if p in ['anthropic', 'copilot', 'gemini'] else 'oauth_external') for p in ['nous', 'openai-codex', 'xai-oauth', 'minimax-oauth', 'anthropic', 'qwen-oauth', 'copilot', 'gemini']}
auth._load_auth_store = load
# Like stock: drop both places of one provider, then save the store once.
def clear_provider_auth(provider_id=None):
    value = load()
    outcome = os.environ.get('CREDENTIALS_TEST_CLEAR')
    found = [s for s in ('providers', 'credential_pool') if provider_id in value.get(s, {}) and s != outcome]
    for section in found: del value[section][provider_id]
    if outcome == 'failure': raise RuntimeError('PRIVATE-CLEAR-FAILURE')
    if found: save(value)
    return bool(found)
auth.clear_provider_auth = clear_provider_auth
config.load_env = lambda: {}
def read_config():
    p = Path(os.environ['HERMES_HOME']) / 'config.json'
    return json.loads(p.read_text()) if p.exists() else {'model': {'provider': 'gemini', 'default': 'gemini-test'}}
def save_config(value):
    p = Path(os.environ['HERMES_HOME']) / 'config.json'
    temporary = p.with_suffix('.tmp')
    temporary.write_text(json.dumps(value))
    if os.environ.get('CREDENTIALS_TEST_CONFIG_FAILURE'): raise RuntimeError('PRIVATE-SAVE-FAILURE')
    os.replace(temporary, p)
config.read_raw_config_readonly = read_config
config.load_config = read_config
config.save_config = save_config
route_identity = types.ModuleType('hermes_cli.route_identity')
route_identity.drop_stale_model_route = lambda *args: ({}, False)
sys.modules[route_identity.__name__] = route_identity
def challenge_data(*args, **kwargs):
    outcome = os.environ.get('CREDENTIALS_TEST_OAUTH_ERROR')
    if outcome:
        error = RuntimeError('PRIVATE-OAUTH-TEXT')
        if outcome == 'expired_token': error.oauth_error_code = outcome
        else: error.code = outcome
        if os.environ.get('CREDENTIALS_TEST_OAUTH_WRAP'): raise SystemExit('PRIVATE-WRAPPED-TEXT') from error
        raise error
    return {'verification_uri_complete': 'https://example.test/device?user_code=CODE', 'verification_uri': 'https://example.test/device', 'user_code': 'ABCD-EFGH', 'expires_in': 120, 'expired_in': int((time.time() + 45) * 1000) if os.environ.get('CREDENTIALS_TEST_MINIMAX_ABSOLUTE') else 120, 'interval': 5, 'device_auth_id': 'private-id'}
auth._request_device_code = challenge_data
codex._codex_request_device_code = challenge_data
xai._xai_oauth_request_device_code = challenge_data
auth._minimax_request_user_code = challenge_data
def creds():
    return {'access_token': 'FAKE-PRIVATE-TOKEN', 'tokens': {'access_token': 'FAKE-PRIVATE-TOKEN'}}
def nous(*args, **kwargs):
    auth._request_device_code(); return creds()
def codex_login():
    codex._codex_request_device_code(); return creds()
def xai_login(args):
    xai._xai_oauth_request_device_code(); return creds()
def minimax(args):
    auth._minimax_request_user_code(); value = creds(); auth._minimax_save_auth_state(value); return value
auth._nous_device_code_login = nous
auth._codex_device_code_login = codex_login
auth._minimax_save_auth_state = lambda value: save({'providers': {'minimax-oauth': value}, 'credential_pool': {}})
auth.persist_nous_credentials = lambda value, **kwargs: CredentialPool().add_entry(value)
commands._unsuppress_provider_sources = lambda p: None
@dataclass(frozen=True)
class OAuthSpec:
    login: object
    token: object
    source: str
    fields: object
    activate_first: bool = True
    auth_type: str = 'oauth'
commands._OAuthAddSpec = OAuthSpec
commands._OAUTH_ADD_SPECS = {p: OAuthSpec(login=fn, token=lambda c: c['access_token'], source='manual', fields=lambda c, p: {}) for p, fn in [('openai-codex', lambda args: codex_login()), ('xai-oauth', xai_login), ('minimax-oauth', minimax)]}
def add(args):
    if args.auth_type == 'api-key':
        value = load(); value['credential_pool'].setdefault(args.provider, []).append({'access_token': args.api_key, 'auth_type': 'api_key', 'source': 'manual'}); save(value); print(args.api_key)
    elif args.provider == 'nous': commands._add_nous_oauth_credential(args, args.provider)
    else: CredentialPool().add_entry(commands._OAUTH_ADD_SPECS[args.provider].login(args))
commands.auth_add_command = add

# Runtime metadata and supervisor discovery use the same stock API boundary.
gateway_cli = types.ModuleType('hermes_cli.gateway')
gateway_package = types.ModuleType('gateway')
status_module = types.ModuleType('gateway.status')
for module in [gateway_cli, gateway_package, status_module]: sys.modules[module.__name__] = module
hermes_cli.gateway = gateway_cli
gateway_cli._installed_service_kind = lambda: os.environ.get('CREDENTIALS_TEST_SUPERVISOR')
def runtime():
    p = Path(os.environ['HERMES_HOME']) / 'restart.json'
    return json.loads(p.read_text()) if p.exists() else {}
status_module.get_running_pid = lambda **kwargs: runtime().get('pid', 12345 if os.environ.get('CREDENTIALS_TEST_EXTERNAL') else None)
status_module.read_runtime_status = lambda: runtime()
# Readiness tests advance logical time only after the child publishes its
# starting state. Successful startup cannot lose a 600-ms race to host load.
readiness_tick = 0.0
def readiness_clock():
    global readiness_tick
    if runtime().get('gateway_state') == 'starting': readiness_tick = 1.0
    return readiness_tick
time.monotonic = readiness_clock

supervised_restart = types.ModuleType('hermes_cli.gateway_supervised_restart')
supervised_restart.gateway_declares_external_supervisor = lambda pid: bool(os.environ.get('CREDENTIALS_TEST_EXTERNAL'))
sys.modules[supervised_restart.__name__] = supervised_restart
# Hermes v1.1.0 moved this guard and dropped the underscore. Like stock, it
# prints and exits when a service owns the PID.
def refuse_restart(pid):
    if str(pid) == os.environ.get('CREDENTIALS_TEST_SERVICE_PID'):
        print('PRIVATE-GUARD-TEXT'); sys.exit(1)
restart_guard = os.environ.get('CREDENTIALS_TEST_RESTART_GUARD', 'old')
if restart_guard == 'old': gateway_cli._refuse_restart_of_service_managed_gateway = refuse_restart
if restart_guard == 'new': supervised_restart.refuse_restart_of_service_managed_gateway = refuse_restart

dashboard = types.ModuleType('hermes_cli.main_dashboard')
dashboard._get_pid_cgroup_path = lambda pid: '/user.slice/unbound-connector.service' if os.environ.get('CREDENTIALS_TEST_CGROUP') else None
sys.modules[dashboard.__name__] = dashboard

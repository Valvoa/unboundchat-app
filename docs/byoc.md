# Bring your own cloud: provisioning core

The app can set up an agent on a new server in your own Hetzner Cloud or
DigitalOcean account. The phone calls the provider directly over HTTPS. No
provider token goes to UnboundChat servers or the connector. The app can
optionally keep that token in the account's secure storage.

`CloudInitRenderer.render` writes the server's start-up configuration. It needs
a signed, single-use pairing input made on the phone. Without one it stops with
a state-conflict error, before a plan is saved or a server is created.

The connector checks the signature and the expiry time later, on the new server.
**If the input has expired by then, you already pay for the server, but pairing is
refused.** Delete that server and start again.

The iOS and macOS apps never offer this setup. The others offer it only in a build
that has a connector release address and a relay address. A build made with
`config/example.json` has neither, so it does not show it. The tests here use fake providers: they create no real server.

## What is created and what it costs

- One Ubuntu 24.04 x86 server, its boot disk, and a public IPv4 address.
- One cloud firewall, with **no incoming rules**, attached at creation.
  DigitalOcean also gets a unique tag, created before the firewall and droplet.
- A locked, non-root `unbound` user; native, commit-pinned Hermes; the Unbound
  Connector; systemd services; unattended security updates; a host firewall.
  No SSH keys are sent. SSH is masked, root login is disabled, and no inbound
  application or management port is allowed. The host firewall permits
  loopback and replies to outbound connections. The connector uses localhost.
- No paid backups, volumes, floating IPs, load balancers or DNS records are
  requested. Docker is not installed.

The provider bills you directly, including while the app is closed or setup
fails. A stopped server can still cost money. Delete it to stop server charges.
The catalog exposes hourly/monthly API quotes, locations and currency. Hetzner
quotes use gross prices and the account's `/pricing` currency. DigitalOcean
quotes use USD. Public OS images are included in compute prices. Taxes, public
IPv4, traffic overages and model-provider use can add charges. Check your cloud
console for the full bill; the compute quote is not a total-cost promise.

## Open bootstrap and trust

The bundled inspection cloud-init is in
`lib/services/byoc/data/cloud_init_template.dart`. `renderForInspection` is for
review and local schema/shell tests only. It is not the paid setup API.
It installs binaries, leaves both application services disabled, writes a
`blocked` status and exits 78. It must never be sent to a cloud provider.

Inputs are the connector version, **SHA-256 of
`unbound-connector-linux-x64`**, full Hermes commit and profile display name.
The digest pins the executable, not `install.sh`. The app takes these values
from `lib/features/byoc/data/byoc_release_pins.dart`. `packaging/install.sh`
sets up a service as well as copying the executable, so the template does not use
it. It downloads and checks the binary directly, then installs it at
`/usr/local/bin/unbound-connector`.

Native Hermes still uses upstream `scripts/install.sh --commit <sha>
--non-interactive`, run as `unbound`, without sudo. Docker is not introduced.
The inspection sample carries **no secrets**. The real setup adds the pairing
input, which holds a single-use pairing secret and a one-time relay token. A
script on the server overwrites both in the local cloud-init files. It cannot
erase the copy that the provider keeps. Model API keys never go into this
configuration: after pairing, the app sends them to the server end-to-end
encrypted.

## Connector commands

The connector's source is in `connector/`.
The parser and path contract is pinned in
`test/unit/services/byoc/connector_cli_fixture.dart`, with source paths and Git
blob hashes. The invocation test extracts generated shell/systemd commands and
checks their flags and operands against that snapshot, without a sibling checkout
or network dependency in CI.

Actual commands include:

```text
unbound-connector install --user
unbound-connector install --system
unbound-connector serve --config /home/unbound/.config/unbound-connector/config.json
unbound-connector serve --config <config> --boot-pair <pairing input>
unbound-connector bindings add <profile>
unbound-connector pair --config /home/unbound/.config/unbound-connector/config.json
```

`--user` is a switch, not an account argument. User install writes
`~/.config/systemd/user/unbound-connector.service` and runs `systemctl --user`.
System install uses the dedicated `unbound-connector` account, not `unbound`.
After a fresh install the service stays disabled and waits until you pair it in
the app. If pairing is already configured, both modes enable and start it at once.
The inspection template instead writes a disabled system unit with
`User=unbound`, explicit config path, and `serve --config ...`. Its data
directory matches the user-mode default:
`/home/unbound/.local/share/unbound-connector`, mode 0700. In that unit,
`HOME=/home/unbound` selects that user's paths.
Hermes still uses `HERMES_HOME=/home/unbound/.hermes`.

`bindings add` prints a private stock-Hermes enrollment command and asks the
operator before running it. Do not parse/eval its printed shell command. `pair`
creates a real QR through the mode-0600 `<dataDir>/pairing.sock`, then requires
matching SAS (short check-code) consent on both the console and device.

A cloud server has no console to confirm on, so the real setup differs:

1. The connector does not listen for incoming connections from the internet. Its
   `e2e.hosted` setting makes it connect out to the relay mailbox.
2. `serve --boot-pair` reads the pairing input once. The phone and the connector
   prove to each other that they know the secret, without a QR or a check-code.
   **Anyone who reads the setup data before pairing ends could pair in place of
   the server.** See [`boot_pairing_v1`](../protocol/extensions/boot_pairing_v1.md).
3. The connector then enrolls itself with the local Hermes gateway.
4. Secure actions need an independent witness. On our relay the connector uses
   the relay's own one. With another relay, set `e2e.witness`; without it these
   actions are refused with `witness_required`.

## App pairing integration

`BootPairingCoordinator` in `lib/services/byoc/` makes the pairing input and
waits for the connector's answer. Setup reports success only after the phone has
checked the connector's proof and signatures and has saved the signed device
list. A started server or an open port alone does not count as paired.

## Saved progress and safe resume

`ProvisioningOrchestrator` saves the plan before any cloud change, then intent
before each create and the receipt immediately afterwards.
`FileProvisioningStore` flushes a sibling `.next` file, renames it and checks
the saved bytes. It holds an OS lock for the operation and rejects a second
local caller. Supply an existing private, account-owned directory and keep the
account ownership lease for the whole operation. Keep the journal device-local
and out of sync/portable backups. A lost journal must not be replaced with a new
plan until the cloud account has been checked for existing paid resources.
Power-loss durability and native storage retirement need device qualification.

Saved data is only provider, operation id, region, size, image, phase, firewall
id, server id and action id. It has no token, cloud-init or pairing secret.
Use a new random 16–48 character lowercase alphanumeric operation id per
confirmed plan. Resource names/labels/tags use `unbound-<operationId>`.

After a crash, intent without a receipt is reconciled by that exact operation
label/tag. If no resource is visible, the result stays **UNKNOWN**: there is
no automatic second create. A timeout or 5xx can hide a successful paid write.
Check the console and wait for provider consistency before deciding what to
do. Known 401/403/422/429 rejections permit an explicit retry. Never delete the
journal just to retry a create. The injected `ConnectorReachability` must
authenticate the intended connector and paired device keys, and have no
provisioning side effects. Its timeout leaves `waitingConnector` resumable.

## Cancel and destroy

After the owner confirms, call `cancel(token: ..., confirmed: true)`. It
uses a token for the same cloud account, reconciles unknown creates, deletes the owned server, waits until the server
is absent, and deletes the firewall (and DigitalOcean tag). If deletion times
out, the journal stays `cancelling`; repeat the confirmed cleanup. The saved
cancelled receipt prevents a later resume from recreating anything. An active
operation holds the journal lock: let it settle before cleanup. No automatic
rollback destroys a paid server without owner confirmation.

You can also delete the server and matching firewall/tag in your provider's
console. Use the saved IDs and `unbound-<operationId>` name. Check separately
for any backups or extra resources you added yourself. If the phone is lost,
the provider console remains the way to stop charges. Provider-generated root
password fields are discarded by the client; no root/SSH credential is stored,
returned by this core, or used to manage the server.

## References

- [Hetzner Cloud API](https://docs.hetzner.cloud/reference/cloud): servers,
  firewalls, pricing, actions, labels and 32 KiB user-data limit.
- [DigitalOcean Droplet API](https://docs.digitalocean.com/products/droplets/reference/api/droplets/):
  create body, action links, tags and 64 KiB user-data limit.
- [DigitalOcean Firewall API](https://docs.digitalocean.com/products/networking/firewalls/reference/api/):
  inbound/outbound rules and tag selectors.
- [Hermes installation](https://hermes-agent.nousresearch.com/docs/getting-started/installation):
  native non-interactive install. Read-only upstream checkout inspected at
  `$HOME/src/hermes-agent`.

// SPDX-License-Identifier: MIT
/// Ubuntu 24.04, native Hermes. Placeholders are substituted by the renderer
/// only: release URL/key, connector version/digest, Hermes commit and profile.
/// Keeping this as Dart data bundles it without changing the asset manifest.
const byocCloudInitTemplate = r'''#cloud-config
# INSPECTION ONLY: outbound mailbox/bootstrap pairing is not in this connector.
package_update: true
package_upgrade: true
disable_root: true
ssh_pwauth: false
users:
  - name: unbound
    homedir: /home/unbound
    shell: /bin/bash
    lock_passwd: true
    sudo: null
bootcmd:
  - [systemctl, mask, --now, ssh.service, ssh.socket]
packages:
  - ca-certificates
  - curl
  - git
  - python3
  - python3-venv
  - dbus-user-session
  - build-essential
  - nftables
  - unattended-upgrades
write_files:
  - path: /usr/local/bin/unbound-connector.release-public.pem
    owner: root:root
    permissions: '0644'
    content: |
      {{CONNECTOR_RELEASE_PUBLIC_KEY}}
  - path: /etc/apt/apt.conf.d/20auto-upgrades
    permissions: '0644'
    content: |
      APT::Periodic::Update-Package-Lists "1";
      APT::Periodic::Unattended-Upgrade "1";
  - path: /etc/nftables.conf
    permissions: '0600'
    content: |
      flush ruleset
      table inet unbound {
        chain input {
          type filter hook input priority 0; policy drop;
          iifname "lo" accept
          ct state established,related accept
        }
        chain forward {
          type filter hook forward priority 0; policy drop;
        }
        chain output {
          type filter hook output priority 0; policy accept;
        }
      }
  - path: /home/unbound/.config/unbound-connector/config.json
    owner: unbound:unbound
    defer: true
    permissions: '0600'
    content: |
      {"dataDir":"/home/unbound/.local/share/unbound-connector","listen":{"host":"127.0.0.1","port":8787},"logLevel":"info"}
  - path: /etc/systemd/system/unbound-connector.service
    permissions: '0644'
    content: |
      [Unit]
      Description=Unbound Connector (deployment configuration required)
      After=network-online.target
      Wants=network-online.target
      StartLimitIntervalSec=0
      [Service]
      User=unbound
      Group=unbound
      Environment=HOME=/home/unbound
      # %U is the system manager UID (0), even with User=unbound.
      EnvironmentFile=/etc/unbound-connector-session.env
      # Linger starts the user bus at boot; retry until its socket is ready.
      ExecStartPre=/usr/bin/test -S ${XDG_RUNTIME_DIR}/bus
      UMask=0077
      ExecStart=/usr/local/bin/unbound-connector serve --config /home/unbound/.config/unbound-connector/config.json
      NoNewPrivileges=true
      ProtectSystem=strict
      ProtectHome=read-only
      ReadWritePaths=/home/unbound/.local/share/unbound-connector /home/unbound/.hermes
      PrivateTmp=true
      Restart=on-failure
      RestartSec=5
      [Install]
      WantedBy=multi-user.target
  - path: /etc/systemd/system/unbound-connector-update.service
    permissions: '0644'
    content: |
      [Unit]
      Description=Update Unbound Connector from signed releases
      After=network-online.target
      Wants=network-online.target
      ConditionPathExists=/home/unbound/.config/unbound-connector/config.json

      [Service]
      Type=oneshot
      ExecStart="/usr/local/bin/unbound-connector" update --automatic --system --config "/home/unbound/.config/unbound-connector/config.json" --allow-remote
      Environment="CONNECTOR_RELEASE_BASE_URL={{CONNECTOR_RELEASE_BASE_URL}}"
      UMask=0077
      NoNewPrivileges=true
      ProtectSystem=strict
      ProtectHome=read-only
      PrivateTmp=true
      PrivateDevices=true
      ProtectKernelTunables=true
      ProtectKernelModules=true
      ProtectControlGroups=true
      RestrictSUIDSGID=true
      RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
      ReadWritePaths="/usr/local/bin" "/etc/systemd/system" "/home/unbound/.local/share/unbound-connector"
      TimeoutStartSec=15min
      StandardOutput=journal
      StandardError=journal
  - path: /etc/systemd/system/unbound-connector-update.timer
    permissions: '0644'
    content: |
      [Unit]
      Description=Keep Unbound Connector on the latest signed release

      [Timer]
      OnCalendar=daily
      OnBootSec=10min
      RandomizedDelaySec=5min
      Persistent=true
      Unit=unbound-connector-update.service

      [Install]
      WantedBy=timers.target
  - path: /usr/local/sbin/unbound-cloud-init-cleanup
    permissions: '0700'
    content: |
      import json
      import os
      from pathlib import Path
      import re
      import stat
      import subprocess
      import sys
      import time

      boot = Path('/home/unbound/.local/share/unbound-connector/boot-pair.json')
      secrets = []

      def event(outcome, **fields):
          sys.stdout.write(json.dumps({'event': 'byoc.cloud_init_scrub.' + outcome,
                                       **fields}) + '\n')
          sys.stdout.flush()

      def scrub():
          started = time.monotonic()
          event('started')
          count = 0
          # Equal-length edits preserve pickle framing, JSON and MIME syntax.
          # Never unpickle as root or delete datasource/once-per-instance state.
          def walk_error(error):
              raise error
          paths = []
          for root in [Path('/var/lib/cloud'), Path('/run/cloud-init')]:
              if root.exists():
                  for directory, _, names in os.walk(root, onerror=walk_error):
                      paths.extend(Path(directory) / name for name in names)
          for path in paths:
              if path.is_symlink() or not path.is_file():
                  continue
              original = path.read_bytes()
              clean = original
              for secret in secrets:
                  clean = clean.replace(secret, b'0' * len(secret))
              if clean == original:
                  continue
              mode = stat.S_IMODE(path.stat().st_mode)
              try:
                  path.chmod(mode | stat.S_IWUSR)
                  with path.open('r+b') as writer:
                      if writer.write(clean) != len(clean):
                          raise OSError('short_write')
                      writer.flush()
                      os.fsync(writer.fileno())
                      writer.seek(0)
                      if writer.read() != clean:
                          raise OSError('readback_mismatch')
              finally:
                  path.chmod(mode)
              count += 1
          event('ok', count=count, elapsed_ms=int((time.monotonic() - started) * 1000))

      result = 70
      try:
          if boot.exists():
              data = json.loads(boot.read_text())
              for name in ['secret', 'candidate_token']:
                  value = data.get(name)
                  if value is not None:
                      if not isinstance(value, str) or not re.fullmatch('[0-9a-f]{64}', value):
                          raise ValueError('invalid_boot_input')
                      secrets.append(value.encode('ascii'))
              if not secrets:
                  raise ValueError('missing_boot_secret')
              del data
          scrub()
          result = subprocess.call(sys.argv[1:])
      except Exception as error:
          event('failed', error_type=type(error).__name__, error_code='cloud_init_scrub_failed')
          result = 70
      finally:
          try:
              # Keep the matchers in memory: the connector may consume boot first.
              scrub()
          except Exception as error:
              event('failed', error_type=type(error).__name__, error_code='cloud_init_scrub_failed')
              result = 70
          if result != 0:
              try:
                  boot.unlink(missing_ok=True)
              except OSError as error:
                  event('failed', error_type=type(error).__name__, error_code='cloud_init_scrub_failed')
                  result = 70
      sys.exit(result)
  - path: /usr/local/sbin/unbound-bootstrap
    permissions: '0700'
    content: |
      #!/usr/bin/env bash
      set -euo pipefail
      umask 077
      connector_version={{CONNECTOR_VERSION}}
      connector_sha256={{CONNECTOR_SHA256}}
      hermes_commit={{HERMES_COMMIT}}
      profile={{PROFILE_NAME}}
      stage=install
      install -d -m 0700 /var/lib/unbound
      finish() {
        result=$?
        if [ "$result" -ne 0 ]; then
          if [ "$stage" = gateway_enrollment ] && [ "$result" -eq 124 ]; then
            printf '%s\n' '{"phase":"unknown"}' > /var/lib/unbound/status.json
            printf '{"event":"byoc.bootstrap.timedOut","stage":"%s","error_type":"Timeout","error_code":"byoc_gateway_enrollment_timed_out","elapsed_ms":%s}\n' "$stage" "$((SECONDS * 1000))"
          else
            printf '%s\n' '{"phase":"failed"}' > /var/lib/unbound/status.json
            printf '{"event":"byoc.bootstrap.failed","stage":"%s","error_type":"ProcessExit","error_code":"byoc_bootstrap_failed","exit_code":%s,"elapsed_ms":%s}\n' "$stage" "$result" "$((SECONDS * 1000))"
          fi
        fi
      }
      trap finish EXIT
      printf '%s\n' '{"event":"byoc.bootstrap.started"}'
      printf '%s\n' '{"phase":"installing"}' > /var/lib/unbound/status.json
      # The outer cleanup owner scrubs caches before and after this installer.
      nft -f /etc/nftables.conf
      systemctl enable nftables unattended-upgrades
      stage=swap
      printf '%s\n' '{"event":"byoc.swap.started"}'
      active_swap=$(swapon --show=NAME --noheadings)
      if [ -n "$active_swap" ]; then
        printf '%s\n' '{"event":"byoc.swap.skipped","reason":"already_active"}'
      else
        free_kb=$(df -Pk / | awk 'NR == 2 {print $4}')
        test "$free_kb" -ge 0
        if [ "$free_kb" -lt 8388608 ]; then
          printf '{"event":"byoc.swap.skipped","reason":"low_disk","free_mb":%s}\n' "$((free_kb / 1024))"
        else
          ram_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
          test "$ram_kb" -gt 0
          size_mb=2048
          if [ "$ram_kb" -le 4194304 ]; then size_mb=4096; fi
          # Refuse links or special files before allocating as root.
          test ! -L /swapfile
          if [ -e /swapfile ]; then test -f /swapfile; fi
          if ! fallocate -l "${size_mb}M" /swapfile; then
            printf '%s\n' '{"event":"byoc.swap.degraded","error_type":"ProcessExit","error_code":"byoc_swap_fallocate_failed"}'
            dd if=/dev/zero of=/swapfile bs=1M count="$size_mb" status=none
          fi
          chmod 600 /swapfile
          mkswap /swapfile
          swapon /swapfile
          swap_entry=$(awk '$1 == "/swapfile" && $3 == "swap" {print 1}' /etc/fstab)
          if [ -z "$swap_entry" ]; then
            printf '%s\n' '/swapfile none swap sw 0 0' >> /etc/fstab
          fi
          printf '%s\n' 'vm.swappiness=10' > /etc/sysctl.d/99-unbound-swap.conf
          sysctl -p /etc/sysctl.d/99-unbound-swap.conf
          printf '{"event":"byoc.swap.ok","size_mb":%s}\n' "$size_mb"
        fi
      fi
      stage=install
      # This profile deliberately supports x86_64 only; select matching images.
      test "$(uname -m)" = x86_64
      release="{{CONNECTOR_RELEASE_BASE_URL}}/v${connector_version}/unbound-connector-linux-x64"
      curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
        --proto-redir '=https' \
        --connect-timeout 15 --max-time 120 "$release" \
        --output /var/lib/unbound/unbound-connector-linux-x64
      printf '%s  %s\n' "$connector_sha256" /var/lib/unbound/unbound-connector-linux-x64 \
        | sha256sum --check --status
      # packaging/install.sh also starts a service. Install the checked binary
      # directly so no service can start without its E2E deployment settings.
      install -m 0755 /var/lib/unbound/unbound-connector-linux-x64 /usr/local/bin/unbound-connector
      rm -f /var/lib/unbound/unbound-connector-linux-x64
      install -d -o unbound -g unbound -m 0700 \
        /home/unbound/.config/unbound-connector \
        /home/unbound/.local/share/unbound-connector
      curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
        --proto-redir '=https' --connect-timeout 15 --max-time 120 \
        "https://raw.githubusercontent.com/NousResearch/hermes-agent/${hermes_commit}/scripts/install.sh" \
        --output /home/unbound/install-hermes.sh
      chown unbound:unbound /home/unbound/install-hermes.sh
      runuser -u unbound -- env HOME=/home/unbound bash /home/unbound/install-hermes.sh \
        --commit "$hermes_commit" --non-interactive
      rm -f /home/unbound/install-hermes.sh
      # Real bindings add needs operator-approved stock enrollment. Real pair
      # creates a QR and requires console SAS consent. Neither imports a file.
      # Do not invent unattended flags or start without TLS/hosted routing.
      printf '%s\n' '{"phase":"blocked"}' > /var/lib/unbound/status.json
      trap - EXIT
      exit 78
runcmd:
  - [python3, /usr/local/sbin/unbound-cloud-init-cleanup, /usr/local/sbin/unbound-bootstrap]
''';

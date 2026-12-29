// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../core/config/backend_build_profile.dart';
import '../../core/config/connector_release_public_key.dart';
import 'byoc_models.dart';
import 'data/cloud_init_template.dart';

/// Inputs for a native Hermes installation on Ubuntu 24.04.
final class CloudInitParameters {
  const CloudInitParameters({
    required this.connectorVersion,
    required this.connectorSha256,
    required this.hermesCommit,
    required this.profileName,
    this.bootPairing,
  });

  final String connectorVersion;

  /// Trusted SHA-256 of unbound-connector-linux-x64, not install.sh.
  final String connectorSha256;
  final String hermesCommit;

  /// Canonical stock Hermes profile ID, never a display label.
  final String profileName;
  final Map<String, dynamic>? bootPairing;

  CloudInitParameters withBootPairing(Map<String, dynamic> input) =>
      CloudInitParameters(
        connectorVersion: connectorVersion,
        connectorSha256: connectorSha256,
        hermesCommit: hermesCommit,
        profileName: profileName,
        bootPairing: input,
      );
}

/// Only a signed, device-bound boot input may enable paid provisioning.
final class CloudInitRenderer {
  /// Provider limits apply to UTF-8 bytes, before JSON transport encoding.
  String render(CloudInitParameters parameters, {required int maxBytes}) {
    if (!RegExp(
      r'^[a-z0-9][a-z0-9_-]{0,63}$',
    ).hasMatch(parameters.profileName)) {
      throw const ByocException.conflict(ByocConflict.bootstrapProfileInvalid);
    }
    final input = parameters.bootPairing;
    if (input == null) {
      throw const ByocException.conflict(ByocConflict.bootstrapMissing);
    }
    final setup = input['setup'];
    if (setup is! Map<String, dynamic> ||
        setup['extension'] != 'boot_pairing_v1' ||
        setup['mode'] != 'e2e_v1' ||
        input.keys.toSet().difference({
          'setup',
          'setup_signature',
          'secret',
          'candidate_token',
        }).isNotEmpty ||
        (input.length != 3 && input.length != 4) ||
        (input.containsKey('candidate_token') &&
            !RegExp(
              r'^[0-9a-f]{64}$',
            ).hasMatch(input['candidate_token'] as String? ?? '')) ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(input['secret'] as String? ?? '') ||
        !RegExp(
          r'^[0-9a-f]{128}$',
        ).hasMatch(input['setup_signature'] as String? ?? '')) {
      throw const ByocException.conflict(ByocConflict.bootstrapShapeInvalid);
    }
    final rawUrl = setup['url'];
    final url = rawUrl is String ? Uri.tryParse(rawUrl) : null;
    final binding = setup['binding'];
    if (url == null ||
        !['https', 'wss'].contains(url.scheme) ||
        url.host.isEmpty ||
        url.userInfo.isNotEmpty ||
        url.hasQuery ||
        url.hasFragment ||
        url.path != '/e2e/v1' ||
        binding is! String ||
        !RegExp(r'^gw-[A-Za-z0-9_-]{1,80}$').hasMatch(binding)) {
      throw const ByocException.conflict(ByocConflict.bootstrapRouteInvalid);
    }
    var output = renderForInspection(parameters, maxBytes: maxBytes);
    final config = jsonEncode({
      'dataDir': '/home/unbound/.local/share/unbound-connector',
      'listen': {'host': '127.0.0.1', 'port': 8787},
      'logLevel': 'info',
      'releaseBaseUrl': BackendBuildProfile.selected.connectorReleaseBaseUrl,
      'e2e': {
        'hosted': {
          'url': url.replace(scheme: 'wss').toString(),
          'binding': binding,
          'profile': parameters.profileName,
        },
      },
    });
    output = output.replaceFirst(
      '# INSPECTION ONLY: outbound mailbox/bootstrap pairing is not in this connector.\n',
      '',
    );
    output = output.replaceFirst(
      RegExp(r'      \{"dataDir":.*\}'),
      '      $config',
    );
    output = output.replaceFirst(
      '  - path: /etc/systemd/system/unbound-connector.service',
      "  - path: /home/unbound/.local/share/unbound-connector/boot-pair.json\n"
          "    owner: unbound:unbound\n    defer: true\n    permissions: '0600'\n    content: |\n"
          '      ${jsonEncode(input)}\n'
          '  - path: /etc/systemd/system/unbound-connector.service',
    );
    output = output.replaceFirst(
      'serve --config /home/unbound/.config/unbound-connector/config.json',
      'serve --config /home/unbound/.config/unbound-connector/config.json --boot-pair /home/unbound/.local/share/unbound-connector/boot-pair.json',
    );
    // The stock launcher takes install/runtime locks even for gateway enroll.
    // Named-profile enrollment needs that store as well as its credential homes.
    output = output.replaceFirst(
      'ReadWritePaths=/home/unbound/.local/share/unbound-connector /home/unbound/.hermes',
      'ReadWritePaths=/home/unbound/.local/share/unbound-connector '
          '${parameters.profileName == 'default' ? '/home/unbound/.hermes' : '/home/unbound/.hermes/profiles/${parameters.profileName} /home/unbound/.hermes/shared /home/unbound/.hermes/installs'}',
    );
    output = output.replaceFirst(
      'Environment=HOME=/home/unbound',
      'Environment=HOME=/home/unbound\n      Environment=PATH=/home/unbound/.local/bin:/usr/local/bin:/usr/bin:/bin',
    );
    output = output.replaceFirst(
      '        if [ "\$result" -ne 0 ]; then',
      '        if [ "\$result" -ne 0 ]; then\n'
          '          rm -f /home/unbound/.local/share/unbound-connector/boot-pair.json',
    );
    output = output.replaceFirst(
      'Description=Unbound Connector (deployment configuration required)',
      'Description=Unbound Connector',
    );
    final blocked = output.indexOf(
      '      # Real bindings add needs operator-approved stock enrollment.',
    );
    final commands = output.indexOf('runcmd:', blocked);
    output = output.replaceRange(
      blocked,
      commands,
      '      stage=profile_create\n'
      '      if [ "\$profile" != default ]; then\n'
      '        runuser -u unbound -- env HOME=/home/unbound /home/unbound/.local/bin/hermes profile create "\$profile" --no-alias </dev/null >/dev/null 2>&1\n'
      '        stage=gateway_configure\n'
      '        runuser -u unbound -- env HOME=/home/unbound /home/unbound/.local/bin/hermes --profile "\$profile" config set gateway.standalone true </dev/null\n'
      '      fi\n'
      // Stock d923a5eb: profiles.resolve_profile_env, auth._auth_file_path,
      // auth_nous._nous_shared_auth_dir; atomic writes need the parent dirs.
      '      stage=shared_auth_home\n'
      '      install -d -o unbound -g unbound -m 0700 /home/unbound/.hermes/shared\n'
      '      stage=user_id\n'
      '      unbound_uid=\$(id -u unbound)\n'
      '      stage=linger\n'
      '      loginctl enable-linger unbound\n'
      '      stage=user_manager\n'
      '      systemctl start "user@\$unbound_uid.service"\n'
      // Use the real account UID: systemd.unit documents %U as manager UID.
      '      printf "XDG_RUNTIME_DIR=/run/user/%s\\nDBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/%s/bus\\n" "\$unbound_uid" "\$unbound_uid" > /etc/unbound-connector-session.env\n'
      // Enrollment writes the profile's relay URL and secret. Starting the
      // gateway first freezes a transport with no credentials (or no adapter).
      '      stage=connector_reload\n'
      '      systemctl daemon-reload\n'
      '      stage=connector_start\n'
      '      systemctl enable --now unbound-connector.service unbound-connector-update.timer\n'
      '      stage=gateway_enrollment\n'
      '      hermes_env=/home/unbound/.hermes/.env\n'
      '      if [ "\$profile" != default ]; then\n'
      '        hermes_env="/home/unbound/.hermes/profiles/\$profile/.env"\n'
      '      fi\n'
      "      printf '%s\\n' '{\"event\":\"byoc.gateway_enrollment.started\"}'\n"
      // Do not source a user-writable .env as root or print its credentials.
      '      timeout 30s runuser -u unbound -- env HOME=/home/unbound sh -c \'until grep -qs "^GATEWAY_RELAY_SECRET=." "\$1" && grep -qs "^GATEWAY_RELAY_URL=." "\$1"; do sleep 1; done\' sh "\$hermes_env" </dev/null\n'
      "      printf '%s\\n' '{\"event\":\"byoc.gateway_enrollment.ok\"}'\n"
      // gateway install has no --user flag. The non-root account selects user
      // scope; linger restores its bus and the stock service after reboot.
      '      stage=gateway_install\n'
      '      runuser -u unbound -- env HOME=/home/unbound XDG_RUNTIME_DIR="/run/user/\$unbound_uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/\$unbound_uid/bus" /home/unbound/.local/bin/hermes --profile "\$profile" gateway install --start-on-login --start-now </dev/null\n'
      "      printf '{\"event\":\"byoc.bootstrap.ok\",\"elapsed_ms\":%s}\\n' \"\$((SECONDS * 1000))\"\n"
      "      printf '%s\\n' '{\"phase\":\"started\"}' > /var/lib/unbound/status.json\n"
      '      trap - EXIT\n',
    );
    checkUserDataSize(output, maxBytes: maxBytes);
    return output;
  }

  /// Audit artifact only. It installs binaries but never starts an unpaired
  /// service. Do not pass this to a provider; [render] is the paid setup path.
  String renderForInspection(
    CloudInitParameters parameters, {
    required int maxBytes,
  }) {
    final baseUrl = BackendBuildProfile.selected.connectorReleaseBaseUrl;
    if (baseUrl.isEmpty) {
      throw const ByocException.conflict(ByocConflict.releaseOriginMissing);
    }
    _require(
      RegExp(r'^\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?$'),
      parameters.connectorVersion,
    );
    _require(RegExp(r'^[a-f0-9]{64}$'), parameters.connectorSha256);
    _require(RegExp(r'^[a-f0-9]{40}$'), parameters.hermesCommit);
    final name = parameters.profileName;
    if (name.isEmpty ||
        name.length > 100 ||
        name.runes.any(
          (r) => r < 32 || (r >= 127 && r <= 159) || r == 0x2028 || r == 0x2029,
        )) {
      throw const FormatException('Invalid BYOC profile');
    }
    final substitutions = {
      'CONNECTOR_RELEASE_BASE_URL': baseUrl,
      'CONNECTOR_RELEASE_PUBLIC_KEY': connectorReleasePublicKeyPem
          .trimRight()
          .replaceAll('\n', '\n      '),
      'CONNECTOR_VERSION': _shell(parameters.connectorVersion),
      'CONNECTOR_SHA256': _shell(parameters.connectorSha256),
      'HERMES_COMMIT': _shell(parameters.hermesCommit),
      'PROFILE_NAME': _shell(name),
    };
    final output = byocCloudInitTemplate.replaceAllMapped(
      RegExp(r'\{\{([A-Z0-9_]+)\}\}'),
      (match) => substitutions[match[1]]!,
    );
    checkUserDataSize(output, maxBytes: maxBytes);
    return output;
  }

  static void _require(RegExp pattern, String value) {
    if (!pattern.hasMatch(value) ||
        value.contains('\n') ||
        value.contains('\r')) {
      throw const FormatException('Invalid BYOC bootstrap value');
    }
  }

  static String _shell(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";
}

/// Shared by rendering and provider clients, including callers with raw data.
void checkUserDataSize(String userData, {required int maxBytes}) {
  if (maxBytes <= 0 || utf8.encode(userData).length > maxBytes) {
    throw const FormatException('BYOC user data exceeds provider limit');
  }
}

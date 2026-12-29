// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/byoc/cloud_init_renderer.dart';
import 'package:yaml/yaml.dart';

import 'cloud_init_renderer_test.dart' show sample;

String renderBoot(String profile) {
  final vector =
      jsonDecode(
            File('protocol/vectors/boot-pairing-v1.json').readAsStringSync(),
          )
          as Map<String, dynamic>;
  return CloudInitRenderer().render(
    sample(profile: profile).withBootPairing({
      'setup': vector['commit']['transcript']['setup'],
      'setup_signature': 'aa' * 64,
      'secret': vector['secret'],
      'candidate_token': '73' * 32,
    }),
    maxBytes: 32768,
  );
}

void main() {
  for (final profile in ['default', 'marko-agent']) {
    test('$profile permits stock runtime and credential homes with hardening', () {
      final output = renderBoot(profile);
      final config = loadYaml(output) as YamlMap;
      expect(config['packages'], contains('dbus-user-session'));
      final files = (config['write_files'] as YamlList).cast<YamlMap>();
      final units = files.where(
        (file) => (file['path'] as String).contains('/systemd/'),
      );
      expect(units.length, 3);
      final unit =
          units.singleWhere(
                (file) =>
                    file['path'] ==
                    '/etc/systemd/system/unbound-connector.service',
              )['content']
              as String;
      expect(unit, contains('User=unbound\nGroup=unbound\n'));
      expect(unit, contains('NoNewPrivileges=true\n'));
      expect(unit, contains('ProtectSystem=strict\n'));
      expect(unit, contains('ProtectHome=read-only\n'));
      expect(unit, contains('PrivateTmp=true\n'));
      expect(
        unit
            .split('\n')
            .singleWhere((line) => line.startsWith('ReadWritePaths=')),
        'ReadWritePaths=/home/unbound/.local/share/unbound-connector '
        '${profile == 'default' ? '/home/unbound/.hermes' : '/home/unbound/.hermes/profiles/$profile /home/unbound/.hermes/shared /home/unbound/.hermes/installs'}',
      );
      expect(
        unit,
        contains('EnvironmentFile=/etc/unbound-connector-session.env'),
      );
      expect(unit, isNot(contains('Environment=XDG_RUNTIME_DIR=/run/user/%U')));
      expect(
        unit,
        contains(r'ExecStartPre=/usr/bin/test -S ${XDG_RUNTIME_DIR}/bus'),
      );
      expect(unit, contains('StartLimitIntervalSec=0\n'));
      expect(unit, contains('Restart=on-failure\nRestartSec=5\n'));
      expect(unit, contains('WantedBy=multi-user.target'));
      expect(output, contains('loginctl enable-linger unbound'));
      expect(output, contains(r'systemctl start "user@$unbound_uid.service"'));
      expect(output, contains(r'unbound_uid=$(id -u unbound)'));
      expect(output, isNot(contains('unbound-hermes.service')));
      expect(output, isNot(contains('/usr/local/bin/unbound-hermes')));
      // Stock d923a5eb refuses a new named-profile service with exit 78.
      // The connector enrolls and restarts this exact profile, so it must own
      // its gateway rather than be an unserved secondary of the default one.
      final standalone = output.indexOf('config set gateway.standalone true');
      expect(standalone, greaterThan(output.indexOf('profile create')));
      expect(standalone, lessThan(output.indexOf('gateway install')));
      // The shell probe below verifies that default never executes this block.
      expect(
        output,
        contains(
          'if [ "\$profile" != default ]; then\n'
          '        runuser -u unbound',
        ),
      );
      expect(
        output,
        contains(
          'timeout 30s runuser -u unbound -- env HOME=/home/unbound sh -c',
        ),
      );
      expect(output, isNot(contains('gateway install --force')));
      final install = output
          .split('\n')
          .singleWhere((line) => line.contains('gateway install'));
      expect(install, contains('runuser -u unbound -- env HOME=/home/unbound'));
      expect(install, contains(r'XDG_RUNTIME_DIR="/run/user/$unbound_uid"'));
      expect(
        install,
        contains(
          r'DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$unbound_uid/bus"',
        ),
      );
      expect(install, contains('--start-on-login --start-now </dev/null'));
      expect(install, isNot(contains('--system')));
      expect(install, isNot(contains('--user')));
      expect(
        output.indexOf('loginctl enable-linger'),
        lessThan(output.indexOf('gateway install')),
      );
      expect(
        output.indexOf('enable --now unbound-connector'),
        lessThan(output.indexOf('stage=gateway_enrollment')),
      );
      expect(
        output.indexOf('stage=gateway_enrollment'),
        lessThan(output.indexOf('gateway install')),
      );
    });
  }

  final outputs = {
    'inspection': CloudInitRenderer().renderForInspection(
      sample(),
      maxBytes: 32768,
    ),
    'default': renderBoot('default'),
    'marko-agent': renderBoot('marko-agent'),
  };
  for (final entry in outputs.entries) {
    test('${entry.key} units pass systemd-analyze verify offline', () async {
      final dir = await Directory('build').createTemp('byoc-unit-test-');
      addTearDown(() => dir.delete(recursive: true));
      final yaml = File('${dir.path}/cloud-init.yaml');
      await yaml.writeAsString(entry.value);
      final result = await Process.run('/usr/bin/python3', [
        'test/unit/services/byoc/cloud_init_systemd_probe.py',
        yaml.path,
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stdout, contains('systemd-analyze verify: exit 0'));
    });
  }

  for (final profile in ['default', 'marko-agent']) {
    final failures = [
      '',
      if (profile != 'default') ...['profile_create', 'gateway_configure'],
      'install',
      'id',
      'loginctl',
      'systemctl_start',
      'systemctl_daemon-reload',
      'systemctl_enable',
      'gateway_enrollment',
      'gateway_enrollment_timeout',
      'gateway_install',
    ];
    for (final failure in failures) {
      test(
        '$profile boot tail ${failure.isEmpty ? 'ok' : failure} preserves status and logs',
        () async {
          final dir = await Directory('build').createTemp('byoc-boot-test-');
          addTearDown(() => dir.delete(recursive: true));
          final yaml = File('${dir.path}/cloud-init.yaml');
          await yaml.writeAsString(renderBoot(profile));
          final result = await Process.run('/usr/bin/python3', [
            'test/unit/services/byoc/cloud_init_systemd_probe.py',
            yaml.path,
            profile,
            failure,
          ]);
          expect(
            result.exitCode,
            0,
            reason: '${result.stdout}\n${result.stderr}',
          );
          expect(result.stdout, contains('passed'));
        },
      );
    }
  }
  for (final outcome in ['ready', 'missing_secret', 'missing_url']) {
    test('gateway waits for local enrollment: $outcome', () async {
      final dir = await Directory('build').createTemp('byoc-enrollment-test-');
      addTearDown(() => dir.delete(recursive: true));
      final yaml = File('${dir.path}/cloud-init.yaml');
      await yaml.writeAsString(renderBoot('marko-agent'));
      final result = await Process.run('/usr/bin/python3', [
        'test/unit/services/byoc/cloud_init_systemd_probe.py',
        yaml.path,
        'enrollment',
        outcome,
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stdout, contains('enrollment readiness: $outcome passed'));
    });
  }
}

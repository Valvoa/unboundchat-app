// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';
import 'package:unboundchat/services/byoc/cloud_init_renderer.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';

import '../../../helpers/deployment_fixtures.dart';

CloudInitParameters sample({
  String version = '1.2.3',
  String? sha,
  String? commit,
  String profile = "Marko's agent: [home] #1",
}) => CloudInitParameters(
  connectorVersion: version,
  connectorSha256: sha ?? List.filled(64, 'a').join(),
  hermesCommit: commit ?? List.filled(40, 'b').join(),
  profileName: profile,
);

void main() {
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  test('download URL follows the selected deployment with no default host', () {
    final values = DeploymentFixtures.values('staging')
      ..[BackendBuildProfileDefines.connectorReleaseBaseUrl] =
          'https://staging.example.test/custom/connector';
    BackendBuildProfile.debugSelectedOverride = BackendBuildProfile.fromValues(
      values,
    );
    final output = CloudInitRenderer().renderForInspection(
      sample(),
      maxBytes: 32768,
    );
    expect(
      output,
      contains(
        r'release="https://staging.example.test/custom/connector/v${connector_version}/unbound-connector-linux-x64"',
      ),
    );
    expect(output, isNot(contains('https://unboundchat.net')));
    BackendBuildProfile.debugSelectedOverride =
        BackendBuildProfile.unconfigured;
    expect(
      () => CloudInitRenderer().renderForInspection(sample(), maxBytes: 32768),
      throwsA(isA<ByocException>()),
    );
  });

  test(
    'every input is escaped or rejected before YAML and shell insertion',
    () {
      final renderer = CloudInitRenderer();
      final output = renderer.renderForInspection(sample(), maxBytes: 32768);
      expect(output, contains("'Marko'\"'\"'s agent: [home] #1'"));
      for (final attack in [
        'x\nwrite_files:',
        '\r',
        '\u0000',
        r'$(touch /pwn)',
        '`id`',
      ]) {
        expect(
          () => renderer.renderForInspection(
            sample(version: attack),
            maxBytes: 32768,
          ),
          throwsFormatException,
        );
        expect(
          () => renderer.renderForInspection(
            sample(sha: attack),
            maxBytes: 32768,
          ),
          throwsFormatException,
        );
        expect(
          () => renderer.renderForInspection(
            sample(commit: attack),
            maxBytes: 32768,
          ),
          throwsFormatException,
        );
      }
      for (final control in [
        'a\nb',
        'a\rb',
        'a\u0000b',
        'a\tb',
        'a\u0085b',
        'a\u2028b',
      ]) {
        expect(
          () => renderer.renderForInspection(
            sample(profile: control),
            maxBytes: 32768,
          ),
          throwsFormatException,
        );
      }
      // Even shell syntax in a display name must stay inside a quoted argument.
      expect(
        renderer.renderForInspection(
          sample(profile: r'$(id); `id` "x"'),
          maxBytes: 32768,
        ),
        contains("'\$(id); `id` \"x\"'"),
      );
    },
  );

  test('inspection bootstrap denies inbound and carries no credentials', () {
    final output = CloudInitRenderer().renderForInspection(
      sample(),
      maxBytes: 32768,
    );
    expect(output, contains('policy drop;'));
    expect(output, contains('ct state established,related accept'));
    expect(output, isNot(contains('dport')));
    expect(output, isNot(contains('ssh_authorized_keys')));
    expect(output, isNot(contains('NOPASSWD')));
    expect(output, isNot(contains('OPENROUTER_API_KEY')));
    expect(output, isNot(contains('OPENAI_API_KEY')));
    expect(output, isNot(contains('Authorization')));
    expect(output, isNot(contains('pairing_secret')));
    expect(output, isNot(contains('--bootstrap-file')));
    expect(output, contains('trap finish EXIT'));
    expect(output, contains('sha256sum --check --status'));
    expect(output, contains('"host":"127.0.0.1","port":8787'));
    expect(output, isNot(contains('enable --now')));
    expect(output, contains('exit 78'));
  });

  test(
    'YAML preserves quoted values, and the bundled shell parses without running',
    () async {
      final output = CloudInitRenderer().renderForInspection(
        sample(profile: r'''Agent's "home": [x] # ${danger}; `id`'''),
        maxBytes: 32768,
      );
      final config = loadYaml(output) as YamlMap;
      final files = (config['write_files'] as YamlList).cast<YamlMap>();
      final firewall =
          files.singleWhere((f) => f['path'] == '/etc/nftables.conf')['content']
              as String;
      final input = firewall.split('chain input {')[1].split('}')[0];
      expect(input.trim().split('\n').map((l) => l.trim()), [
        'type filter hook input priority 0; policy drop;',
        'iifname "lo" accept',
        'ct state established,related accept',
      ]);
      final dir = await Directory('build/p9-byoc').create(recursive: true);
      await File('${dir.path}/cloud-init.sample.yaml').writeAsString(output);
      final scripts = files.where(
        (f) => (f['content'] as String).startsWith('#!'),
      );
      expect(scripts, isNotEmpty);
      for (final file in scripts) {
        final shell = File(
          '${dir.path}/${(file['path'] as String).split('/').last}.sample.sh',
        );
        await shell.writeAsString(file['content'] as String);
        final result = await Process.run('bash', ['-n', shell.path]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
      }
      final script =
          files.singleWhere(
                (f) => f['path'] == '/usr/local/sbin/unbound-bootstrap',
              )['content']
              as String;
      final profileLine = script
          .split('\n')
          .singleWhere((line) => line.startsWith('profile='));
      final quoted = await Process.run('bash', [
        '-c',
        '$profileLine\nprintf "%s" "\$profile"',
      ]);
      expect(quoted.exitCode, 0);
      expect(quoted.stdout, r'''Agent's "home": [x] # ${danger}; `id`''');
    },
  );

  test(
    'paid setup refuses the unsupported connector before returning user-data',
    () {
      expect(
        () => CloudInitRenderer().render(sample(), maxBytes: 32768),
        throwsA(
          isA<ByocException>().having(
            (error) => error.failure,
            'failure',
            ByocFailure.stateConflict,
          ),
        ),
      );
    },
  );

  test('limits use UTF-8 bytes, including exact-boundary values', () {
    expect(() => checkUserDataSize('é', maxBytes: 1), throwsFormatException);
    checkUserDataSize('é', maxBytes: 2);
    final renderer = CloudInitRenderer();
    final output = renderer.renderForInspection(sample(), maxBytes: 65536);
    final bytes = utf8.encode(output).length;
    expect(renderer.renderForInspection(sample(), maxBytes: bytes), output);
    expect(
      () => renderer.renderForInspection(sample(), maxBytes: bytes - 1),
      throwsFormatException,
    );
  });
}

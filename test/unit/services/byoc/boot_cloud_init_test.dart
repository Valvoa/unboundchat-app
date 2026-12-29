// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';
import 'package:unboundchat/services/byoc/cloud_init_renderer.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/digital_ocean_client.dart';
import 'package:unboundchat/services/byoc/hetzner_cloud_client.dart';
import 'package:unboundchat/features/byoc/data/byoc_release_pins.dart';
import '../../../helpers/public_copy.dart';
import 'cloud_init_renderer_test.dart' show sample;

void main() {
  test(
    'production boot cloud-init matches the reviewed snapshot and profile',
    () async {
      final v =
          jsonDecode(
                File(
                  'protocol/vectors/boot-pairing-v1.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      final input = <String, dynamic>{
        'setup': v['commit']['transcript']['setup'],
        'setup_signature': 'aa' * 64,
        'secret': v['secret'],
        'candidate_token': '73' * 32,
      };
      final pins = ByocReleasePins.current!;
      final output = CloudInitRenderer().render(
        sample(
          profile: 'marko-agent',
          version: pins.connectorVersion,
          sha: pins.connectorSha256,
          commit: pins.hermesCommit,
        ).withBootPairing(input),
        maxBytes: 32768,
      );
      expect(
        output,
        withoutLicenceLine(
          File('test/fixtures/byoc_boot_cloud_init.yaml').readAsStringSync(),
        ),
      );
      final hetzner = HetznerCloudClient();
      final digitalOcean = DigitalOceanClient();
      addTearDown(hetzner.close);
      addTearDown(digitalOcean.close);
      for (final client in [hetzner, digitalOcean]) {
        final providerInput = {
          ...input,
          'setup': {
            ...input['setup'] as Map<String, dynamic>,
            'provider': client.provider.name,
          },
        };
        final providerOutput = CloudInitRenderer().render(
          sample(
            profile: 'marko-agent',
            version: pins.connectorVersion,
            sha: pins.connectorSha256,
            commit: pins.hermesCommit,
          ).withBootPairing(providerInput),
          maxBytes: client.userDataLimit,
        );
        final bytes = utf8.encode(providerOutput).length;
        expect(bytes, lessThan(client.userDataLimit));
        expect(providerOutput, contains('stage=swap'));
        // Pin the measured production fixture size for each provider.
        expect(bytes, client.provider == ByocProvider.hetzner ? 16230 : 16235);
      }
      expect(
        () => CloudInitRenderer().render(
          sample().withBootPairing(input),
          maxBytes: 32768,
        ),
        throwsA(
          isA<ByocException>().having(
            (e) => e.failure,
            'failure',
            ByocFailure.stateConflict,
          ),
        ),
      );
      expect(
        output,
        contains(
          r'https://unboundchat.net/connector/v${connector_version}/unbound-connector-linux-x64',
        ),
      );
      expect(output, contains(pins.connectorSha256));
      expect(output, contains('sha256sum --check --status'));
      expect(output, isNot(contains('github.com/Valvoa/unboundchat/releases')));
      expect(output, contains(r'hermes profile create "$profile" --no-alias'));
      final config = loadYaml(output) as YamlMap;
      final files = (config['write_files'] as YamlList).cast<YamlMap>();
      final timer = files.singleWhere(
        (f) =>
            f['path'] == '/etc/systemd/system/unbound-connector-update.timer',
      );
      expect(timer['permissions'], '0644');
      expect(timer['content'], contains('OnBootSec=10min'));
      expect(timer['content'], contains('OnCalendar=daily'));
      expect(timer['content'], contains('RandomizedDelaySec=5min'));
      expect(timer['content'], contains('Persistent=true'));
      final updater = files.singleWhere(
        (f) =>
            f['path'] == '/etc/systemd/system/unbound-connector-update.service',
      );
      expect(updater['content'], contains('Type=oneshot'));
      expect(updater['content'], contains('update --automatic --system'));
      expect(updater['content'], isNot(contains('User=unbound')));
      expect(
        output,
        contains('unbound-connector.service unbound-connector-update.timer'),
      );
      final boot = files.singleWhere(
        (f) => (f['path'] as String).endsWith('/boot-pair.json'),
      );
      expect(boot['permissions'], '0600');
      expect(boot['owner'], 'unbound:unbound');
      expect(jsonDecode(boot['content'] as String), input);
      expect(output, isNot(contains('unbound-hermes.service')));
      expect(output, isNot(contains('/usr/local/bin/unbound-hermes')));
      expect(output, contains('loginctl enable-linger unbound'));
      expect(
        output,
        contains(
          r'hermes --profile "$profile" gateway install '
          '--start-on-login --start-now </dev/null',
        ),
      );
      expect(output, contains('enable --now unbound-connector.service'));
      expect(output, isNot(contains('--dev-plaintext')));
      expect(output, isNot(contains('exit 78')));
      final dir = await Directory('build/p9-checks').create(recursive: true);
      for (final file in files.where(
        (f) => (f['content'] as String).startsWith('#!'),
      )) {
        final path =
            '${dir.path}/${(file['path'] as String).split('/').last}.boot.sh';
        await File(path).writeAsString(file['content'] as String);
        expect((await Process.run('bash', ['-n', path])).exitCode, 0);
      }
    },
  );
}

// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/byoc/cloud_init_renderer.dart';

import 'cloud_init_renderer_test.dart' show sample;

void main() {
  for (final provider in ['hetzner', 'digitalOcean', 'configDrive']) {
    for (final outcome in ['ok', 'failed', 'scrub_failed']) {
      test(
        '$provider boot $outcome scrubs caches and keeps reboot state',
        () async {
          final dir = await Directory('build').createTemp('p9-cloud-cache-');
          addTearDown(() => dir.delete(recursive: true));
          final vector =
              jsonDecode(
                    File(
                      'protocol/vectors/boot-pairing-v1.json',
                    ).readAsStringSync(),
                  )
                  as Map<String, dynamic>;
          final input = <String, dynamic>{
            'setup': vector['commit']['transcript']['setup'],
            'setup_signature': 'aa' * 64,
            'secret': vector['secret'],
            'candidate_token': '73' * 32,
          };
          final rendered = File('${dir.path}/rendered.yaml');
          await rendered.writeAsString(
            CloudInitRenderer().render(
              sample(profile: 'default').withBootPairing(input),
              maxBytes: 32768,
            ),
          );
          final result = await Process.run('/usr/bin/python3', [
            'test/unit/services/byoc/cloud_init_cache_probe.py',
            dir.path,
            rendered.path,
            provider,
            outcome,
          ]);
          expect(
            result.exitCode,
            0,
            reason: '${result.stdout}\n${result.stderr}',
          );
          expect(
            result.stdout,
            contains(
              outcome == 'scrub_failed'
                  ? 'scrub failure logged; installer blocked'
                  : 'cache scrub and reboot state passed',
            ),
          );
        },
      );
    }
  }
}

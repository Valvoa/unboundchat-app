// SPDX-License-Identifier: MIT
// Cases share one Chromium launch but each gets a fresh browser context.
// Large pages retain a two-minute per-case deadline under gate shard load.
// The setup budget covers 26 sequential cases plus bounded cleanup/startup.
@Timeout(Duration(minutes: 56))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/browser/browser_cdp_observations.dart';

import '../../../../helpers/public_copy.dart';

void main() {
  final cases = <List<String>>[
    for (final item in [
      'visibleText',
      'cookieText',
      'continuation',
      'order',
      'pruning',
    ])
      [item],
    for (final variant in ['0', '1', '2', '3', '4', 'shadow'])
      ['modal', variant],
    for (final item in ['1', '2', '3', '4', '6', '7', '8']) ['round4', item],
    for (final item in [
      'sensitivity',
      'polish',
      'rework',
      'seam',
      'bounds',
      'reads',
      'states',
      'text',
    ])
      [item],
  ];
  final results = <String, ProcessResult>{};
  String? batchFailure;
  final batchTimeout = Duration(seconds: cases.length * 125 + 70);
  setUpAll(() async {
    if (isPublicCopyWithoutChromium) return;
    Process? process;
    try {
      process = await Process.start('node', [
        'test/unit/services/agent/browser/page_understanding_fixture.mjs',
        '--batch',
        jsonEncode(cases),
      ]);
      final progress = <String, bool>{};
      Map<String, dynamic>? summary;
      final output = StringBuffer();
      final errors = StringBuffer();
      Future<void> readOutput() async {
        await for (final line
            in process!.stdout
                .transform(utf8.decoder)
                .transform(const LineSplitter())) {
          output.writeln(line);
          final event = jsonDecode(line) as Map<String, dynamic>;
          if (event['type'] == 'case') {
            final name = event['name'] as String;
            expect(cases.map((args) => args.join(' ')), contains(name));
            expect(progress, isNot(contains(name)));
            expect(event['passed'], isA<bool>());
            progress[name] = event['passed'] as bool;
            // The shard watchdog counts distinct nonempty lines, ignoring only
            // clock redraws, so forward each completed case immediately.
            stdout.writeln(
              'Page understanding case: $name '
              "${event['passed'] == true ? 'PASS' : 'FAIL'}",
            );
          } else {
            expect(summary, isNull, reason: 'Duplicate batch summary');
            summary = event;
          }
        }
      }

      Future<void> readErrors() async {
        await for (final line
            in process!.stderr
                .transform(utf8.decoder)
                .transform(const LineSplitter())) {
          errors.writeln(line);
          stdout.writeln('Page understanding stderr: $line');
        }
      }

      final outputFuture = readOutput();
      final errorFuture = readErrors();
      final completed = await Future.wait<Object?>([
        process.exitCode,
        outputFuture,
        errorFuture,
      ]).timeout(batchTimeout);
      final exitCode = completed[0] as int;
      if (exitCode != 0) {
        throw StateError('Batch exited $exitCode\n$output\n$errors');
      }
      expect(summary, isNotNull, reason: 'Batch omitted its summary');
      final decoded = summary!;
      expect(decoded['chromiumLaunches'], 1);
      final entries = decoded['results'] as List<dynamic>;
      expect(
        entries.map((dynamic entry) => entry['name']),
        unorderedEquals(cases.map((args) => args.join(' '))),
      );
      for (final entry in entries.cast<Map<String, dynamic>>()) {
        expect(entry['passed'], isA<bool>());
        expect(progress[entry['name']], entry['passed']);
        results[entry['name'] as String] = ProcessResult(
          process.pid,
          entry['passed'] == true ? 0 : 1,
          entry['stdout'] as String,
          entry['error'] ?? '',
        );
      }
      // Surface the measured launch count in the Flutter test log.
      stdout.writeln(
        'Page understanding batch: ${entries.length} cases, '
        '${decoded['chromiumLaunches']} Chromium launch',
      );
    } catch (error, stack) {
      // Record setup failure so every dependent test fails with its own name.
      // Pure Dart CDP tests do not depend on this process.
      batchFailure = 'Page understanding batch failed: $error\n$stack';
      process?.kill(ProcessSignal.sigkill);
    }
  });

  ProcessResult fixture(String mode, [String? variant]) {
    if (skipWithoutChromiumInPublicCopy()) return ProcessResult(0, 0, '', '');
    expect(batchFailure, isNull, reason: batchFailure);
    final name = [mode, ?variant].join(' ');
    expect(results, contains(name), reason: 'Batch omitted $name');
    return results[name]!;
  }

  for (final item in ['visibleText', 'cookieText', 'continuation']) {
    test(
      'round6 $item keeps text pages useful',
      () async {
        final result = fixture(item);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }

  for (final item in ['order', 'pruning']) {
    test(
      'round5 $item keeps page reads safe and stable',
      () async {
        final result = fixture(item);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }

  // Keep a separately reported test for every modal variant.
  for (final variant in ['0', '1', '2', '3', '4', 'shadow']) {
    test(
      'round5 modal $variant survives the node cap',
      () async {
        final result = fixture('modal', variant);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }

  for (final item in ['1', '2', '3', '4', '6', '7', '8']) {
    test(
      'round4 item $item preserves complete reads and meaningful changes',
      () async {
        final result = fixture('round4', item);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }

  test(
    'closed shadows probe bounded candidate nodes without fetching the DOM',
    () async {
      final calls = <String>[];
      final reader = BrowserCdpObservations(
        transport: (method, params) async {
          calls.add(method);
          if (method == 'DOM.describeNode') {
            expect(params, {'backendNodeId': 7, 'depth': 1, 'pierce': true});
            return {
              'node': {
                'backendNodeId': 7,
                'shadowRoots': [
                  {'shadowRootType': 'closed'},
                ],
              },
            };
          }
          return <String, Object?>{};
        },
        isCurrent: () => true,
        sanitizeObservationText: (texts) async => texts,
      );
      final result = await reader.read(doc: 'a' * 32, refs: {7: 'e1'});
      expect(calls, isNot(contains('DOM.getDocument')));
      expect(calls, contains('DOM.describeNode'));
      expect(result.facts['e1']?['closedShadow'], true);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'CDP sanitizer timeout keeps the outcome unknown and drops raw labels',
    () async {
      final reader = BrowserCdpObservations(
        transport: (method, params) async =>
            method == 'Accessibility.getFullAXTree'
            ? {
                'nodes': [
                  {
                    'backendDOMNodeId': 7,
                    'name': {'value': 'private label'},
                  },
                ],
              }
            : <String, Object?>{},
        isCurrent: () => true,
        sanitizeObservationText: (texts) async =>
            throw const BrowserCdpObservationTimeout(),
      );
      final result = await reader.read(doc: 'a' * 32, refs: {7: 'e1'});
      expect(result.features['sanitizer'], 'timedOut');
      expect(result.facts['e1'], isNot(contains('name')));
      expect(result.limited, true);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'page classifier matches every canonical Dart sensitivity rule',
    () async {
      final result = fixture('sensitivity');
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'review polish keeps safe strings, real URLs and compact states',
    () async {
      final result = fixture('polish');
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'review blockers are covered in real Chromium',
    () async {
      final result = fixture('rework');
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'private action-module seam keeps the read-only fence',
    () async {
      final result = fixture('seam');
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
  test(
    'clipped frames and shadow changes keep observation ownership',
    () async {
      final result = fixture('bounds');
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
  test(
    'optional CDP facts are bounded, redacted and lose stale owners',
    () async {
      var current = true;
      final reader = BrowserCdpObservations(
        transport: (method, params) async {
          if (method == 'Accessibility.getFullAXTree') {
            return {
              'nodes': [
                {
                  'backendDOMNodeId': 7,
                  'role': {'value': 'button'},
                  'name': {'value': 'synthetic-secret'},
                  'value': {'value': 'never-export'},
                  'properties': [
                    {
                      'name': 'expanded',
                      'value': {'value': true},
                    },
                  ],
                },
              ],
            };
          }
          if (method == 'DOMSnapshot.captureSnapshot') {
            return {
              'documents': [
                {
                  'nodes': {
                    'backendNodeId': [7],
                    'contentDocumentIndex': {
                      'index': [0],
                      'value': [1],
                    },
                  },
                  'layout': {
                    'nodeIndex': [0],
                    'bounds': [
                      [5, 6, 70, 80],
                    ],
                  },
                },
                {
                  'nodes': {
                    'backendNodeId': [8],
                  },
                  'scrollOffsetX': 3,
                  'scrollOffsetY': 25,
                  'layout': {
                    'nodeIndex': [0],
                    'bounds': [
                      [1, 2, 30, 40],
                    ],
                  },
                },
              ],
            };
          }
          throw UnsupportedError('private transport detail');
        },
        isCurrent: () => current,
        sanitizeObservationText: (texts) async => [
          for (final text in texts)
            text.replaceAll('synthetic-secret', '<redacted>'),
        ],
      );
      final result = await reader.read(doc: 'a' * 32, refs: {7: 'e1', 8: 'e2'});
      expect(result.facts['e1']?['name'], '<redacted>');
      expect(result.facts['e1'], isNot(contains('value')));
      expect(result.features['paint'], 'available');
      expect(result.facts['e2']?['frameOwnerRef'], 'e1');
      expect(result.facts['e2']?['documentScroll'], {'x': 3, 'y': 25});
      current = false;
      expect(
        (await reader.read(doc: 'a' * 32, refs: {7: 'e1', 8: 'e2'})).facts,
        isEmpty,
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'page reads redact secrets, bound work and preserve page state',
    () async {
      final result = fixture('reads');
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
  test(
    'page reader shows states and retains scroll containers',
    () async {
      final result = fixture('states');
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
  test(
    'page reader keeps plain text once and uses live slotted refs',
    () async {
      if (skipWithoutChromiumInPublicCopy()) return;
      final result = fixture('text');
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stdout, contains('page understanding text: PASS'));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

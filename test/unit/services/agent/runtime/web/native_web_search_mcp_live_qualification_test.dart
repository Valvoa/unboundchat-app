// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/web/native_web_search.dart';

/// Explicit public discovery qualification; skipped by normal test runs.
void main() {
  test(
    'actual guarded MCP production helper in two separated public windows',
    () async {
      final directory = Directory(
        Platform.environment['UNBOUND_MCP_QUALIFICATION_DIRECTORY']!,
      );
      if (directory.existsSync()) {
        throw StateError('Qualification output must be a new directory');
      }
      directory.createSync(recursive: true);
      final corpusFile = File(
        Platform.environment['UNBOUND_MCP_QUALIFICATION_CORPUS']!,
      );
      final corpusBytes = corpusFile.readAsBytesSync();
      final corpus = jsonDecode(utf8.decode(corpusBytes)) as Map;
      final questions = (corpus['questions'] as List).cast<Map>();
      expect(questions, hasLength(30));
      expect(questions.map((q) => q['id']).toSet(), hasLength(30));
      final digest = sha256.convert(corpusBytes).toString();
      // One helper retains one ephemeral Parallel session for this campaign.
      final search = NativeWebSearch();
      final stoppedProviders = <String>{};
      final campaign = <Map<String, Object?>>[];
      File('${directory.path}/started.json').writeAsStringSync(
        jsonEncode({
          'started_utc': DateTime.now().toUtc().toIso8601String(),
          'corpus_sha256': digest,
          'session_policy': 'one_helper_same_parallel_session_both_windows',
        }),
      );
      for (var window = 1; window <= 2; window++) {
        final start = DateTime.now().toUtc();
        final watch = Stopwatch()..start();
        final cancellation = Completer<void>();
        // Reserve one second for cancellation and receipt publication.
        final timer = Timer(const Duration(seconds: 599), () {
          if (!cancellation.isCompleted) cancellation.complete();
        });
        final rows = <Map<String, Object?>>[];
        Map<String, Object?> receipt() => {
          'version': 1,
          'scope': 'production_helper_public_discovery_not_whole60_answers',
          'window': window,
          'started_utc': start.toIso8601String(),
          'captured_utc': DateTime.now().toUtc().toIso8601String(),
          'elapsed_ms': watch.elapsedMilliseconds,
          'corpus_sha256': digest,
          'automatic_fallback': false,
          'extraction_calls': 0,
          'model_calls': 0,
          'paid_credentials': false,
          'transport': 'actual_PublicUrlFetchTransport_guarded_POST_512KiB',
          'session_policy': 'same_NativeWebSearch_instance_both_windows',
          'stopped_providers': stoppedProviders.toList(),
          'qualification_status':
              rows.length == 60 && rows.every((row) => row['status'] == 'ok')
              ? 'complete_public_discovery_observations_only'
              : 'incomplete_public_discovery',
          'rows': rows,
        };
        void publish() => File(
          '${directory.path}/window-$window.json',
        ).writeAsStringSync(jsonEncode(receipt()));
        try {
          for (final backend in ['exa_mcp', 'parallel_mcp']) {
            if (stoppedProviders.contains(backend)) continue;
            for (final question in questions) {
              if (cancellation.isCompleted || watch.elapsed.inSeconds >= 599) {
                break;
              }
              final call = Stopwatch()..start();
              final result = await search.search(
                question['query'] as String,
                backend: backend,
                limit: 5,
                cancellationSignal: cancellation.future,
              );
              expect(result['backend'], backend);
              expect(result['requested_backend'], backend);
              expect(result['fallback_from'], isNull);
              final attempts = result['attempts'] as List;
              expect(attempts, hasLength(1));
              final hits = (result['results'] as List? ?? []).cast<Map>();
              final primary = <bool>[];
              final topic = <bool>[];
              var exact = false;
              for (final hit in hits.take(5)) {
                final url = hit['url'] as String? ?? '';
                final uri = Uri.tryParse(url);
                final host = uri?.host ?? '';
                primary.add(
                  (question['primary_hosts'] as List).any(
                    (h) => host == h || host.endsWith('.$h'),
                  ),
                );
                final path = (uri?.path ?? '').toLowerCase();
                final text = [
                  'title',
                  'description',
                  'snippet',
                  'text',
                ].map((key) => hit[key] ?? '').join(' ').toLowerCase();
                topic.add(
                  (question['semantic_path_all'] as List).every(
                        (token) => path.contains('$token'.toLowerCase()),
                      ) &&
                      (question['semantic_text_groups'] as List).every(
                        (group) => (group as List).any(
                          (token) => text.contains('$token'.toLowerCase()),
                        ),
                      ),
                );
                exact |=
                    url.replaceFirst(RegExp(r'/$'), '') ==
                    (question['primary_url'] as String).replaceFirst(
                      RegExp(r'/$'),
                      '',
                    );
              }
              rows.add({
                'question': question['id'],
                'backend': backend,
                'query': question['query'],
                'captured_utc': DateTime.now().toUtc().toIso8601String(),
                'elapsed_ms': call.elapsedMilliseconds,
                'status': result['status'],
                'primary_host_in_top5': primary.any((p) => p),
                'topic_path_text_in_top5': topic.any((p) => p),
                'joint_primary_topic_in_top5': List.generate(
                  primary.length,
                  (i) => primary[i] && topic[i],
                ).any((p) => p),
                'exact_primary_uri_in_top5': exact,
                'result': result,
              });
              // HTTP429/challenge and MCP quota map to blocked. Stop across
              // both windows; never rotate sessions or retry to evade limits.
              if (result['status'] == 'blocked') {
                stoppedProviders.add(backend);
              }
              publish();
              if (stoppedProviders.contains(backend)) break;
            }
          }
        } finally {
          timer.cancel();
          watch.stop();
          publish();
        }
        expect(watch.elapsed, lessThan(const Duration(seconds: 600)));
        final finish = DateTime.now().toUtc();
        campaign.add({...receipt(), 'finished_utc': finish.toIso8601String()});
        File('${directory.path}/campaign.json').writeAsStringSync(
          jsonEncode({'windows': campaign, 'model_calls': 0}),
        );
        if (window == 1) {
          // An asynchronous wait frees the tool caller for independent work.
          // Monotonic delay starts after completion and receipt publication.
          await Future<void>.delayed(const Duration(seconds: 601));
        }
      }
      final firstFinish = DateTime.parse(campaign[0]['finished_utc'] as String);
      final secondStart = DateTime.parse(campaign[1]['started_utc'] as String);
      expect(
        secondStart.difference(firstFinish).inSeconds,
        greaterThanOrEqualTo(600),
      );
    },
    skip:
        Platform.environment['UNBOUND_MCP_QUALIFICATION_DIRECTORY'] == null ||
            Platform.environment['UNBOUND_MCP_QUALIFICATION_CORPUS'] == null
        ? 'Explicit protected output and frozen public corpus required.'
        : false,
    timeout: const Timeout(Duration(minutes: 32)),
  );
}

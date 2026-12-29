// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/web/native_web_search.dart';

void main() {
  test(
    'opt-in public keyless query quality probe records evidence and failures',
    () async {
      final directory =
          Platform.environment['UNBOUND_NATIVE_SEARCH_REPORT_DIRECTORY']!;
      final output = Directory(directory)..createSync(recursive: true);
      final cases = [
        (
          'attention_paper',
          'site:arxiv.org Attention Is All You Need 1706.03762',
          'arxiv.org',
        ),
        ('sqlite_release', 'site:sqlite.org releaselog 3.48.0', 'sqlite.org'),
        ('curl_advisory', 'site:curl.se CVE-2023-38545 SOCKS5', 'curl.se'),
        (
          'postgres_restore',
          'site:postgresql.org docs pg_restore single transaction',
          'postgresql.org',
        ),
        (
          'chromium_deprecation',
          'site:developer.chrome.com deprecating unload event',
          'developer.chrome.com',
        ),
        (
          'nrel_efficiency',
          'site:nrel.gov best research cell efficiency chart',
          'nrel.gov',
        ),
      ];
      final backend =
          Platform.environment['UNBOUND_NATIVE_SEARCH_BACKEND'] ??
          'duckduckgo_lite';
      expect({'duckduckgo_lite', 'bing_rss'}, contains(backend));
      final priorPath =
          Platform.environment['UNBOUND_NATIVE_SEARCH_PRIOR_FAILURE_RECEIPT'];
      final prior = backend == 'bing_rss'
          ? jsonDecode(File(priorPath!).readAsStringSync()) as Map
          : null;
      final rows = <Map<String, Object?>>[];
      final search = NativeWebSearch();
      for (final entry in cases) {
        if (prior != null) {
          final observed = (prior['rows'] as List).whereType<Map>().singleWhere(
            (row) => row['query'] == entry.$2,
          );
          expect((observed['result'] as Map)['backend'], 'duckduckgo_lite');
          expect({
            'blocked',
            'http_error',
            'timed_out',
            'fetch_error',
            'unrecognized_response',
            'oversized',
            'unsupported_response',
          }, contains((observed['result'] as Map)['status']));
        }
        final watch = Stopwatch()..start();
        final result = await search.search(
          entry.$2,
          limit: 5,
          backend: backend,
        );
        final results = result['results'] as List? ?? [];
        final domains = results
            .whereType<Map>()
            .map((r) => Uri.tryParse(r['url'] as String? ?? '')?.host)
            .whereType<String>()
            .toList();
        rows.add({
          'case_id': entry.$1,
          'query': entry.$2,
          'expected_primary_host': entry.$3,
          'primary_host_retrieved': domains.any(
            (h) => h == entry.$3 || h.endsWith('.${entry.$3}'),
          ),
          'elapsed_ms': watch.elapsedMilliseconds,
          'result': result,
        });
      }
      final receipt = {
        'version': 1,
        'captured_utc': DateTime.now().toUtc().toIso8601String(),
        'scope':
            'six_public_queries_not_whole_research_answers_or_stability_proof',
        'automatic_fallback': false,
        'scope_detail':
            'production_helper_transport_probe_not_full_facade_or_model_answer',
        'explicit_backend_requested': backend,
        if (prior != null) 'prior_default_failure_receipt': priorPath,
        'paid_provider_calls': 0,
        'rows': rows,
      };
      File(
        '${output.path}/native-search-live-receipt.json',
      ).writeAsStringSync(jsonEncode(receipt));
      expect(rows, hasLength(6));
      expect(
        rows.every((r) => (r['result'] as Map)['backend'] == backend),
        true,
      );
    },
    skip: Platform.environment['UNBOUND_NATIVE_SEARCH_REPORT_DIRECTORY'] == null
        ? 'Explicit protected output directory required for public live probe; no live quality result is implied by skip.'
        : false,
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

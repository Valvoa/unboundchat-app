// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/features/e2e/data/history_import_provider.dart';

class FakeHistory implements HermesHistoryImportPort {
  final calls = <String>[];
  final jobs = <Map<String, dynamic>>[];
  final beginIds = <String>[];
  List<Map<String, dynamic>> saved = [];
  bool listFails = false;
  bool localFails = false;
  String? failSession;
  String? failBegin;
  Object? beginError;
  String? timeoutBegin;
  String? failControl;
  bool timeoutPage = false;
  bool completeFirstPage = false;
  String? next;
  Completer<void>? pageGate;
  Completer<void>? beginGate;
  final beginStarted = Completer<void>();
  final pageStarted = Completer<void>();
  int pages = 0;
  int? failListPage;
  bool listTimeout = false;
  List<List<Map<String, dynamic>>>? catalog;
  Completer<void>? listGate;
  final listStarted = Completer<void>();
  @override
  Future<List<Map<String, dynamic>>> checkpoints(String gateway) async {
    calls.add('local');
    if (localFails) throw StateError('private-text');
    return saved;
  }

  @override
  Future<Map<String, dynamic>> list(String gateway, String after) async {
    calls.add('list:$after');
    final page = after.startsWith('page-')
        ? int.parse(after.substring(5))
        : after.isEmpty
        ? 0
        : 1;
    if (listFails || page == failListPage) throw StateError('private-text');
    if (listTimeout) throw TimeoutException('private-text');
    if (page > 0 && listGate != null) {
      if (!listStarted.isCompleted) listStarted.complete();
      await listGate!.future;
    }
    if (catalog case final catalog?) {
      return {
        'sessions': catalog[page],
        'next': page + 1 < catalog.length ? 'page-${page + 1}' : null,
      };
    }
    return {
      'sessions': [
        for (final id
            in after.isEmpty
                ? ['private-session-a', 'private-session-b']
                : ['private-session-c'])
          {
            'session': id,
            'title': 'private-title',
            'importedFrom': 'private-platform',
            'startedAt': 1000,
            'messageCount': 2,
          },
      ],
      'next': after.isEmpty ? next : null,
    };
  }

  @override
  Future<Map<String, dynamic>> begin(
    String gateway,
    String session,
    String job,
    String run,
    int total,
  ) async {
    calls.add('begin:$session');
    beginIds.add(job);
    if (!beginStarted.isCompleted) beginStarted.complete();
    if (beginGate != null) {
      await beginGate!.future;
      beginGate = null;
    }
    if (session == failBegin) throw beginError ?? StateError('private-text');
    if (session == timeoutBegin) throw TimeoutException('private-text');
    final result = {
      'conversationId': jobs.length + 1,
      'session': session,
      'job': job,
      'run': run,
      'runTotal': total,
      'state': 'active',
      'cursor': {'after': 0, 'offset': 0},
    };
    jobs.add(result);
    return result;
  }

  @override
  Future<Map<String, dynamic>> page(String gateway, int conversation) async {
    calls.add('page:$conversation');
    pages++;
    if (!pageStarted.isCompleted) pageStarted.complete();
    if (pageGate != null) {
      await pageGate!.future;
      pageGate = null;
    }
    if (timeoutPage) throw TimeoutException('private-text');
    final job = jobs.firstWhere((j) => j['conversationId'] == conversation);
    if (job['session'] == failSession) throw StateError('private-text');
    // The first page advances, the second completes. Cursors stay owned by the port.
    job['state'] = completeFirstPage || pages.isEven ? 'complete' : 'active';
    job['cursor'] = {'after': pages, 'offset': 0};
    return {
      ...job,
      'events': [
        {'text': 'private-text'},
      ],
    };
  }

  @override
  Future<Map<String, dynamic>> control(
    String gateway,
    String command,
    String job,
  ) async {
    calls.add(command);
    if (command == failControl) throw StateError('private-text');
    final savedJob = jobs.firstWhere((j) => j['job'] == job);
    savedJob['state'] = command == 'cancel' ? 'cancelled' : 'active';
    return savedJob;
  }
}

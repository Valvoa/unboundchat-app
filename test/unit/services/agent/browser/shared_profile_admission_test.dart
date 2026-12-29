// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_live_state.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_profile_gate.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/browser_visited_site_store.dart';

import '../../../../helpers/recording_browser_profile_engine.dart';
import '../../../../helpers/service_failure_logs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final scenario in [
    (forget: false, visited: true),
    (forget: true, visited: true),
    (forget: false, visited: false),
  ]) {
    final forget = scenario.forget;
    test(
      'failed A to B erase refuses ${forget ? 'forget' : 'list'} with ${scenario.visited ? 'visited' : 'empty'} index until retry',
      () async {
        SharedPreferences.setMockInitialValues({});
        final preferences = await SharedPreferences.getInstance();
        final logs = captureServiceFailureLogs();
        final engine = RecordingBrowserProfileEngine()
          ..domains.clear()
          ..domains.add('a.example')
          ..erasureError = const BrowserSessionException(
            status: BrowserNavigationStatus.failed,
            errorType: 'browser_engine_unavailable',
          );
        final aSites = SharedPreferencesBrowserVisitedSiteStore(
          identity: LocalDataIdentity.authenticated('a'),
          preferences: () async => preferences,
        );
        final bSites = SharedPreferencesBrowserVisitedSiteStore(
          identity: LocalDataIdentity.authenticated('b'),
          preferences: () async => preferences,
        );
        await aSites.remember('a.example');
        // B has independently visited this domain; the shared cookies still belong to A.
        if (scenario.visited) await bSites.remember('a.example');
        late AgentBrowserSessionService service;
        final gate = AgentBrowserProfileGate(
          clock: () => DateTime.utc(2026, 11, 15),
          erase: () => service.forgetAgentBrowserData(),
        );
        service = AgentBrowserSessionService(
          engine: engine,
          profileGate: gate,
          visitedSites: aSites,
        );
        await gate.depart();
        service = AgentBrowserSessionService(
          engine: engine,
          profileGate: gate,
          visitedSites: bSites,
        );
        expect(
          preferences.containsKey(AgentBrowserProfileGate.pendingKey),
          isTrue,
        );
        await expectLater(
          forget
              ? service.forgetAgentBrowserSite('a.example')
              : service.listAgentBrowserSites(),
          throwsA(
            isA<BrowserSessionException>().having(
              (e) => e.errorType,
              'unavailable',
              'browser_engine_unavailable',
            ),
          ),
        );
        expect(engine.cookieReads, 0);
        expect(engine.siteForgets, 0);
        expect(engine.domains, {'a.example'});
        expect(
          await bSites.hosts(),
          scenario.visited ? ['a.example'] : isEmpty,
        );
        expect(
          logs.any((line) => line.contains('event=agent.browser_erase.failed')),
          isTrue,
        );

        engine.erasureError = null;
        // Retry erases A before inspection, including B's old visited-host index.
        expect(await service.listAgentBrowserSites(), isEmpty);
        expect(engine.domains, isEmpty);
        expect(
          preferences.containsKey(AgentBrowserProfileGate.pendingKey),
          isFalse,
        );
        await bSites.remember('b.example');
        engine.domains.add('b.example');
        expect(await service.listAgentBrowserSites(), ['b.example']);
        expect(engine.cookieReads, 1);
        expect(engine.erasures, 3);
        await service.forgetAgentBrowserSite('b.example');
        expect(engine.siteForgets, 1);
        expect(await service.listAgentBrowserSites(), isEmpty);
        expect(await aSites.hosts(), ['a.example']);
      },
    );
  }

  test(
    'live tab, dialog and handback refuse pending profile recovery',
    () async {
      SharedPreferences.setMockInitialValues({
        AgentBrowserProfileGate.pendingKey: 'pending:0:1',
      });
      final logs = captureServiceFailureLogs();
      final engine = RecordingBrowserProfileEngine()
        ..erasureError = const BrowserSessionException(
          status: BrowserNavigationStatus.failed,
          errorType: 'browser_engine_unavailable',
        );
      late AgentBrowserSessionService service;
      final gate = AgentBrowserProfileGate(
        erase: () => service.forgetAgentBrowserData(),
        clock: () => DateTime.utc(2026, 11, 15),
      );
      service = AgentBrowserSessionService(engine: engine, profileGate: gate);
      final unavailable = throwsA(
        isA<BrowserSessionException>().having(
          (error) => error.errorType,
          'unavailable',
          'browser_engine_unavailable',
        ),
      );
      await expectLater(
        service.switchLiveTab('session', 'tab', userInitiated: true),
        unavailable,
      );
      await expectLater(service.endTakeover('session'), unavailable);
      await expectLater(
        service.answerLiveDialog(
          const AgentBrowserDialog(
            sessionId: 'session',
            tabId: 'tab',
            pageId: 'page',
            id: 'dialog',
            type: 'alert',
            message: '',
            origin: '',
          ),
          accept: true,
        ),
        unavailable,
      );
      expect(engine.erasures, 3);
      expect(
        logs.where((line) => line.contains('event=agent.browser_erase.failed')),
        hasLength(3),
      );
    },
  );
}

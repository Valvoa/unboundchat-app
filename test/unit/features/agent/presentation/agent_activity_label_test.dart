// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/presentation/agent_l10n_helpers.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

/// Completeness gate for the friendly activity labels: every capability
/// registered anywhere under lib/services/agent must have an explicit
/// activity family, so a future capability can never silently fall back to
/// the generic "Working on it" label in the chat run card and run detail.
void main() {
  late AppLocalizations l10n;

  setUpAll(() async {
    l10n = await AppLocalizations.delegate.load(const Locale('en'));
  });

  test('mapped capabilities never fall back to the generic label', () {
    for (final name in agentActivityFamilyByCapability.keys) {
      final label = agentActivityLabel(l10n, action: name, capability: name);
      expect(label, isNotEmpty, reason: name);
      expect(label, isNot(l10n.agentActivityWorkingGeneric), reason: name);
      expect(label, isNot(contains('agent_')), reason: name);
    }
  });

  test('round3 item4: structured browser reads use the browsing activity', () {
    for (final name in [
      'agent_browser_search',
      'agent_browser_find',
      'agent_browser_dropdown_options',
      'agent_browser_dialog_inspect',
    ]) {
      expect(
        agentActivityFamilyByCapability[name],
        AgentActivityFamily.browsingWeb,
        reason: name,
      );
      expect(
        agentActivityLabel(l10n, action: name, capability: name),
        l10n.agentActivityBrowsingWeb,
        reason: name,
      );
      expect(
        agentActivityIcon(name, name),
        agentActivityIcon('agent_browser_snapshot', 'agent_browser_snapshot'),
        reason: name,
      );
    }
  });

  test('legacy browser steps keep action-specific completed labels', () {
    expect(
      agentActivityDoneLabel(l10n, capability: 'agent_browser_snapshot'),
      'Read the page',
    );
    expect(
      agentActivityDoneLabel(l10n, capability: 'agent_browser_click'),
      'Clicked',
    );
    expect(
      agentActivityDoneLabel(l10n, capability: 'agent_browser_type'),
      l10n.agentActivityDoneFilledForm,
    );
  });

  test(
    'workspace revision plural follows English and Russian counts',
    () async {
      expect(l10n.agentRunWorkspaceRevisionsCount(1), '1 workspace revision');
      expect(l10n.agentRunWorkspaceRevisionsCount(2), '2 workspace revisions');
      final russian = await AppLocalizations.delegate.load(const Locale('ru'));
      expect(
        russian.agentRunWorkspaceRevisionsCount(1),
        '1 версия рабочего пространства',
      );
      expect(
        russian.agentRunWorkspaceRevisionsCount(2),
        '2 версии рабочего пространства',
      );
      expect(
        russian.agentRunWorkspaceRevisionsCount(5),
        '5 версий рабочего пространства',
      );
      expect(
        russian.agentRunWorkspaceRevisionsCount(21),
        '21 версия рабочего пространства',
      );
    },
  );

  test('historical form tools retain their completed form label', () {
    expect(
      agentActivityDoneLabel(
        l10n,
        capability: 'agent_browser_apply_form_fill_draft',
      ),
      l10n.agentActivityDoneFilledForm,
    );
  });

  test('orchestrator profile step gets its friendly label', () {
    expect(
      agentActivityLabel(l10n, action: 'updating_profile'),
      l10n.agentActivityUpdatingProfile,
    );
  });

  test('unknown capabilities fall back to the generic label', () {
    expect(
      agentActivityLabel(
        l10n,
        action: 'agent_future_capability',
        capability: 'agent_future_capability',
      ),
      l10n.agentActivityWorkingGeneric,
    );
  });
}

// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/config/backend_build_profile.dart';
import '../../../helpers/deployment_fixtures.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/services/analytics/route_breadcrumbs.dart';

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  test('every real app route has an explicit stable token', () {
    final routes = <String, String>{
      const HomeRoute().location: 'route.home',
      const SettingsRoute().location: 'settings',
      const NewChatRoute().location: 'chat.new',
      const NewChatRoute(initialProjectId: 7).location: 'chat.new',
      const ChatRoute(123).location: 'chat.detail',
      const SearchRoute().location: 'search',
      const ModelSelectionRoute().location: 'models',
      const ModelSelectionRoute(selectedModelKey: 'openai/gpt-4o').location:
          'models',
      const SubscriptionRoute().location: 'subscription',
      const ProjectsRoute().location: 'projects',
      const TasksRoute().location: 'tasks',
      const AssistantHubRoute().location: 'assistant',
      const AssistantHubRoute(tab: 'memories', sourceAgentRunId: 42).location:
          'assistant',
    };

    for (final entry in routes.entries) {
      expect(
        TelemetryBreadcrumbNormalizer.routeToken(entry.key),
        entry.value,
        reason: entry.key,
      );
    }
  });

  test('route normalization is idempotent for every emitted token', () {
    for (final path in [
      '/',
      '/chat/new',
      '/chat/123',
      '/search',
      '/settings',
      '/settings/logs',
      '/models',
      '/subscription',
      '/projects',
      '/tasks',
      '/assistant',
      '/private-conversation-title',
    ]) {
      final token = TelemetryBreadcrumbNormalizer.routeToken(path);
      expect(TelemetryBreadcrumbNormalizer.routeToken(token), token);
    }
    for (final unknown in [
      'route.private_title',
      'chat.secret',
      'settings?x=1',
    ]) {
      expect(
        TelemetryBreadcrumbNormalizer.routeToken(unknown),
        TelemetryBreadcrumbNormalizer.routeFallback,
      );
    }
  });

  test('documented settings log route maps without concrete path data', () {
    expect(
      TelemetryBreadcrumbNormalizer.routeToken('/settings/logs'),
      'settings.logs',
    );
  });

  test('unknown and title-like routes collapse to one fallback', () {
    const title = 'Quarterly Planning Notes';
    final token = TelemetryBreadcrumbNormalizer.routeToken('/chat/$title');

    expect(token, TelemetryBreadcrumbNormalizer.routeFallback);
    expect(token, isNot(contains(title)));
    expect(
      TelemetryBreadcrumbNormalizer.routeToken('/future/private-segment'),
      TelemetryBreadcrumbNormalizer.routeFallback,
    );
  });

  test('HTTP hosts and endpoints use fixed allowlisted tokens', () {
    expect(
      TelemetryBreadcrumbNormalizer.httpHostToken('api.openai.com'),
      'openai',
    );
    expect(
      TelemetryBreadcrumbNormalizer.httpPathToken(
        Uri.parse('https://api.openai.com/v1/chat/completions'),
      ),
      'openai.chat',
    );
    expect(
      TelemetryBreadcrumbNormalizer.httpHostToken('chatgpt.com'),
      'chatgpt',
    );
    expect(
      TelemetryBreadcrumbNormalizer.httpPathToken(
        Uri.parse('https://chatgpt.com/backend-api/codex/responses'),
      ),
      'codex.responses',
    );
    expect(
      TelemetryBreadcrumbNormalizer.httpPathToken(
        Uri.parse('https://chatgpt.com/backend-api/codex/models'),
      ),
      TelemetryBreadcrumbNormalizer.endpointFallback,
    );
    expect(
      TelemetryBreadcrumbNormalizer.httpHostToken(
        'homelab.someones-name.duckdns.org',
      ),
      TelemetryBreadcrumbNormalizer.hostFallback,
    );
    expect(
      TelemetryBreadcrumbNormalizer.httpPathToken(
        Uri.parse(
          'https://blob.example.test/private/report.pdf/'
          '550e8400-e29b-41d4-a716-446655440000',
        ),
      ),
      TelemetryBreadcrumbNormalizer.endpointFallback,
    );
  });

  test('published legal documents have distinct endpoint tokens', () {
    expect(
      TelemetryBreadcrumbNormalizer.httpPathToken(
        Uri.parse('https://unboundchat.net/terms'),
      ),
      'legal.terms',
    );
    expect(
      TelemetryBreadcrumbNormalizer.httpPathToken(
        Uri.parse('https://unboundchat.net/privacy'),
      ),
      'legal.privacy',
    );
  });

  test('Hermes relay hosts get their own token', () {
    expect(
      TelemetryBreadcrumbNormalizer.httpHostToken('hermes.unboundchat.net'),
      'hermes_relay',
    );
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.staging;
    addTearDown(() => BackendBuildProfile.debugSelectedOverride = null);
    expect(
      TelemetryBreadcrumbNormalizer.httpHostToken(
        Uri.parse(DeploymentFixtures.internalStagingHermesRelayOrigin).host,
      ),
      'hermes_relay',
    );
  });
}

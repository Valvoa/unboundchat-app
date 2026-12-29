// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';
import '../../features/chat/domain/engine_ref.dart';

import '../../features/chat/domain/repositories/message_repository.dart'
    show SearchNavigationTarget;

/// Typed navigation targets for the app router (P112).
///
/// Each route renders itself as a URI so every destination is
/// deep-linkable. Inputs that can't ride in a URI (rich navigation
/// payloads) travel via [extra]; pushes that carry callbacks or builder
/// functions stay on `platformPageRoute` until their screens are
/// restructured (P115 settings split, P122 shell merge).
sealed class AppRoute {
  const AppRoute();

  /// URI for this destination, e.g. `/chat/42?project=7`.
  String get location;

  /// Optional non-serializable payload delivered to the route builder.
  Object? get extra => null;
}

class HomeRoute extends AppRoute {
  const HomeRoute();

  static const String path = '/';

  @override
  String get location => path;
}

class SettingsRoute extends AppRoute {
  const SettingsRoute();

  static const String path = '/settings';

  @override
  String get location => path;
}

/// Signed-in device list, with Settings beneath it for cold-link Back.
class DevicesRoute extends AppRoute {
  const DevicesRoute();

  static const String path = '/settings/devices';

  @override
  String get location => path;
}

/// A fresh conversation, optionally scoped to a project.
class NewChatRoute extends AppRoute {
  const NewChatRoute({
    this.initialProjectId,
    this.agentEngine,
    this.autofocus = false,
  });

  static const String path = '/chat/new';
  static const String projectParam = 'project';
  static const String autofocusParam = 'autofocus';

  final int? initialProjectId;
  final HermesEngine? agentEngine;

  /// Explicit first-run handoff; ordinary new chats keep the keyboard closed.
  final bool autofocus;

  @override
  String get location {
    final parameters = <String, String>{
      if (initialProjectId != null) projectParam: '$initialProjectId',
      if (agentEngine != null) 'gateway': agentEngine!.gatewayId,
      if (autofocus) autofocusParam: 'true',
    };
    return Uri(
      path: path,
      queryParameters: parameters.isEmpty ? null : parameters,
    ).toString();
  }
}

/// An existing conversation.
class ChatRoute extends AppRoute {
  const ChatRoute(this.conversationId, {this.searchNavigationTarget});

  static const String path = '/chat/:cid';
  static const String conversationParam = 'cid';

  final int conversationId;

  /// Message ID survives a cold deep link. Search text and ranges stay in
  /// [extra], so user content never enters the URI.
  final SearchNavigationTarget? searchNavigationTarget;

  @override
  String get location => searchNavigationTarget?.messageId == null
      ? '/chat/$conversationId'
      : '/chat/$conversationId?message=${searchNavigationTarget!.messageId}';

  @override
  Object? get extra => searchNavigationTarget;
}

class SearchRoute extends AppRoute {
  const SearchRoute();

  static const String path = '/search';

  @override
  String get location => path;
}

class ModelSelectionRoute extends AppRoute {
  const ModelSelectionRoute({
    this.selectedModelKey,
    this.includeAgents = false,
  });

  static const String path = '/models';
  static const String selectedParam = 'selected';
  static const String agentsParam = 'agents';

  final bool includeAgents;

  /// Model keys contain slashes (`openai/gpt-4o`), so they must be
  /// query-encoded rather than path segments.
  final String? selectedModelKey;

  @override
  String get location {
    final parameters = <String, String>{
      selectedParam: ?selectedModelKey,
      if (includeAgents) agentsParam: 'true',
    };
    return Uri(
      path: path,
      queryParameters: parameters.isEmpty ? null : parameters,
    ).toString();
  }
}

class SubscriptionRoute extends AppRoute {
  const SubscriptionRoute();

  static const String path = '/subscription';

  @override
  String get location => path;
}

class ProjectsRoute extends AppRoute {
  const ProjectsRoute();

  static const String path = '/projects';

  @override
  String get location => path;
}

/// Personal tasks share the workspace navigator with their source chats.
class TasksRoute extends AppRoute {
  const TasksRoute();

  static const String path = '/tasks';

  @override
  String get location => path;
}

/// The Assistant hub (P114): Personas / Skills / Memories.
class AssistantHubRoute extends AppRoute {
  const AssistantHubRoute({this.tab, this.sourceAgentRunId});

  static const String path = '/assistant';
  static const String tabParam = 'tab';
  static const String sourceAgentRunIdParam = 'sourceAgentRunId';

  /// One of 'personas', 'skills', 'memories'; null opens the default tab.
  final String? tab;

  /// Optional provenance filter for the Memories tab.
  final int? sourceAgentRunId;

  @override
  String get location {
    final sourceRun = sourceAgentRunId?.toString();
    final query = <String, String>{
      tabParam: ?tab,
      sourceAgentRunIdParam: ?sourceRun,
    };
    return query.isEmpty
        ? path
        : Uri(path: path, queryParameters: query).toString();
  }
}

extension AppRouteNavigation on BuildContext {
  /// Replace the current stack with [route] (deep-link semantics).
  void goRoute(AppRoute route) =>
      GoRouter.of(this).go(route.location, extra: route.extra);

  /// Push [route] on top of the current stack; completes with the value
  /// passed to `pop`, mirroring `Navigator.push`.
  Future<T?> pushRoute<T extends Object?>(AppRoute route) =>
      GoRouter.of(this).push<T>(route.location, extra: route.extra);
}

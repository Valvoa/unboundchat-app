// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/services/free_tier/agent_free_tier_provider.dart';

/// The no-agent state assumed by free-tier fixtures before agent discovery.
/// Keep the real free-mode policy while avoiding local storage and discovery I/O.
List<Override> noSavedFreeTierAgentOverrides() => [
  savedFreeTierAgentPresenceProvider.overrideWith((_) async => false),
  chatEngineCatalogProvider.overrideWith(
    (_) => Stream.value(const ChatEngineCatalog(agents: [])),
  ),
];

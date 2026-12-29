// SPDX-License-Identifier: MIT
import '../../../../core/local_data/identity_pinned_reader.dart';

import '../../../../features/agent/domain/agent_capability.dart';
import '../contracts/run_context_registry.dart';
import 'cron_tool_family.dart';
import 'schedule_provider.dart';

/// Resolves the scheduler only when a cron command reaches the kernel.
final class DeferredCronCapability implements AgentCapabilityExecutor {
  const DeferredCronCapability(this.ref, {this.contexts});

  final IdentityPinnedReader ref;
  final RuntimeRunContextRegistry? contexts;

  @override
  AgentCapabilityDefinition get definition =>
      CronJobCapability.capabilityDefinition;

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final engine = await ref.read(runtimeScheduleEngineProvider.future);
    return CronJobCapability(
      engine,
      contexts ?? ref.read(runtimeRunContextRegistryProvider),
    ).execute(call);
  }
}

// SPDX-License-Identifier: MIT
import 'package:unbound_platform/unbound_platform.dart';

import '../agent/trace/agent_tool_fault.dart';

/// The only app report permitted for a content-free tool fault.
abstract final class AgentToolFaultEvent {
  /// Builds a sample from the shared content-free contract.
  static DiagnosticReport fromFault(AgentToolFault fault) {
    final tool = fault.toolLabel.value;
    final code = AgentFaultCode.wireValue(fault.faultCode);
    return scrub(
      DiagnosticReport(
        message: 'agent tool fault: $tool $code',
        level: DiagnosticLevel.warning,
        fingerprint: ['agent-tool-fault', tool, code],
        tags: {
          'tool': tool,
          'fault_code': code,
          'stage': fault.stage.name,
          'recovered': fault.recovered?.toString() ?? 'unknown',
          'unknown_effect': '${fault.unknownEffect}',
          'origin': fault.origin ?? 'unknown',
        },
      ),
    )!;
  }

  /// Rebuilds rather than retaining arbitrary scope data, extras or errors.
  static DiagnosticReport? scrub(DiagnosticReport event) {
    final tags = event.tags;
    final taggedTool = tags['tool'];
    final taggedCode = tags['fault_code'];
    if (event.message != 'agent tool fault: $taggedTool $taggedCode') {
      return null;
    }
    final tool = AgentToolLabel.wireValue(taggedTool);
    final code = AgentFaultCode.wireValue(taggedCode);
    return DiagnosticReport(
      message: 'agent tool fault: $tool $code',
      level: DiagnosticLevel.warning,
      fingerprint: ['agent-tool-fault', tool, code],
      tags: {
        'tool': tool,
        'fault_code': code,
        'stage': AgentFaultStage.values.any((s) => s.name == tags['stage'])
            ? tags['stage']!
            : 'unknown',
        'recovered': _flag(tags['recovered']),
        'unknown_effect': _flag(tags['unknown_effect']),
        'origin': AgentToolFaultDiagnostics.origin(tags['origin']),
      },
    );
  }

  static String _flag(String? value) =>
      value == 'true' || value == 'false' ? value! : 'unknown';
}

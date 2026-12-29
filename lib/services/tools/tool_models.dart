// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../agent/trace/agent_tool_fault.dart';
import '../logging/log_events/agent_tool_argument_events.dart';

/// Represents a tool definition sent to the API
class ToolDefinition {
  final String name;
  final String description;
  final Map<String, dynamic> parametersSchema;

  const ToolDefinition({
    required this.name,
    required this.description,
    required this.parametersSchema,
  });

  Map<String, dynamic> toJson() => {
    'type': 'function',
    'function': {
      'name': name,
      'description': description,
      'parameters': parametersSchema,
    },
  };
}

/// Represents a tool call from the LLM response
class ToolCall {
  final String id;
  final String name;
  final Map<String, dynamic> arguments;

  const ToolCall({
    required this.id,
    required this.name,
    required this.arguments,
  });

  factory ToolCall.fromJson(Map<String, dynamic> json) {
    final function_ = json['function'] as Map<String, dynamic>? ?? {};
    Map<String, dynamic> args;
    final rawArgs = function_['arguments'];
    if (rawArgs is String) {
      try {
        args = jsonDecode(rawArgs) as Map<String, dynamic>;
      } catch (error) {
        if (error is FormatException || error is TypeError) {
          logRawToolArgumentRejection(
            toolLabel: AgentToolLabel.fromBuiltInName(function_['name']),
            rawArguments: rawArgs,
          );
        }
        rethrow;
      }
    } else if (rawArgs is Map<String, dynamic>) {
      args = rawArgs;
    } else {
      args = {};
    }

    return ToolCall(
      id: json['id'] as String? ?? '',
      name: function_['name'] as String? ?? '',
      arguments: args,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'type': 'function',
    'function': {'name': name, 'arguments': jsonEncode(arguments)},
  };

  @override
  String toString() {
    final keys = arguments.keys.map((key) => key.toString()).toList()..sort();
    return 'ToolCall(id: $id, name: $name, '
        'argKeys: ${keys.join(',')}, argCount: ${arguments.length})';
  }
}

/// Represents the result of executing a tool
class ToolResult {
  final String toolCallId;
  final String content;

  const ToolResult({required this.toolCallId, required this.content});

  @override
  String toString() {
    return 'ToolResult(id: $toolCallId, '
        'contentBytes: ${utf8.encode(content).length})';
  }
}

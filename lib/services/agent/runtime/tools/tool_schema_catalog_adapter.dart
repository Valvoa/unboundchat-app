// SPDX-License-Identifier: MIT
import '../contracts/tool_surface.dart';
import '../tool_schemas/hermes_tool_schemas.dart';

const _runtimeCodeTools = <String>{
  'web_extract',
  'read_file',
  'write_file',
  'search_files',
  'patch',
  'skill_view',
};

/// Converts the shipped Hermes schema maps to the function-tool wire shape.
class HermesToolSchemaCatalog implements ToolSchemaCatalog {
  const HermesToolSchemaCatalog();

  @override
  bool has(String hermesName) => hermesToolSchemas.containsKey(hermesName);

  @override
  Map<String, Object?> functionSchema(
    String hermesName, {
    Map<String, Object?> dynamicContext = const {},
  }) {
    final schema = hermesToolSchemas[hermesName];
    if (schema == null) throw ArgumentError.value(hermesName, 'hermesName');
    final enabledCodeTools =
        (dynamicContext['enabledSandboxTools'] as Set<String>?) ??
        _runtimeCodeTools;
    final sandboxTools = <String>{
      ...enabledCodeTools.difference({'web_search'}),
      if (dynamicContext['nativeWebSearchAvailable'] == true) 'web_search',
    };
    final rendered = switch (hermesName) {
      'delegate_task' => buildDelegateTaskSchema(
        maxConcurrentChildren:
            dynamicContext['maxConcurrentChildren'] as int? ?? 3,
      ),
      'execute_code' => buildExecuteCodeSchema(
        enabledSandboxTools: sandboxTools,
      ),
      _ => schema,
    };
    if (hermesName == 'execute_code' &&
        enabledCodeTools.contains('skill_view')) {
      rendered['description'] =
          '${rendered['description']}\n'
          '  tools.skill_view({name, file_path}) -> object\n'
          '    Loads a skill or one of its support files.';
    }
    return {
      'type': 'function',
      'function': Map<String, Object?>.from(rendered),
    };
  }
}

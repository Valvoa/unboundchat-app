/// Registry of the Hermes-named tool schemas the v2 runtime can advertise.
///
/// The runtime freezes one tool list per session (Hermes semantics: the
/// tool bytes never change mid-session, so the prompt prefix stays cached).
/// Session-dependent variants come from the builders in the per-toolset
/// files; this registry holds the default rendering of each tool.
library;

import '../tools/audio/audio_tool_family.dart' show transcribeAudioSchema;

import 'browser_tool_schemas.dart';
import 'core_tool_schemas.dart';
import 'device_tool_schemas.dart';
import 'file_tool_schemas.dart';
import 'media_tool_schemas.dart';
import 'memory_skills_tool_schemas.dart';
import 'tasks_tool_schemas.dart';
import 'terminal_tool_schemas.dart';
import 'web_tool_schemas.dart';

export 'browser_tool_schemas.dart';
export 'core_tool_schemas.dart';
export 'device_tool_schemas.dart';
export 'file_tool_schemas.dart';
export 'media_tool_schemas.dart';
export 'memory_skills_tool_schemas.dart';
export 'tasks_tool_schemas.dart';
export 'terminal_tool_schemas.dart';
export 'web_tool_schemas.dart';

/// Toolsets, named as `cronjob`'s `enabled_toolsets` accepts them.
enum HermesToolset {
  core('core'),
  memorySkills('memory_skills'),
  web('web'),
  browser('browser'),
  files('files'),
  media('media'),
  device('device'),
  tasks('tasks'),
  terminal('terminal');

  const HermesToolset(this.wireName);

  /// The name the model sees (for example in `enabled_toolsets`).
  final String wireName;
}

final Map<String, HermesToolset> _toolsets = {
  'todo_list': HermesToolset.core,
  'clarify': HermesToolset.core,
  'delegate_task': HermesToolset.core,
  'execute_code': HermesToolset.core,
  'cronjob': HermesToolset.core,
  'memory': HermesToolset.memorySkills,
  'session_search': HermesToolset.memorySkills,
  'skills_list': HermesToolset.memorySkills,
  'skill_view': HermesToolset.memorySkills,
  'skill_manage': HermesToolset.memorySkills,
  'web_search': HermesToolset.web,
  'web_extract': HermesToolset.web,
  'browser_navigate': HermesToolset.browser,
  'browser_snapshot': HermesToolset.browser,
  'browser_click': HermesToolset.browser,
  'browser_type': HermesToolset.browser,
  'browser_press': HermesToolset.browser,
  'browser_scroll': HermesToolset.browser,
  'browser_back': HermesToolset.browser,
  'browser_vision': HermesToolset.browser,
  'browser_console': HermesToolset.browser,
  'browser_dialog': HermesToolset.browser,
  'browser_get_images': HermesToolset.browser,
  for (final name in browserAdditionalToolSchemas.keys)
    name: HermesToolset.browser,
  'read_file': HermesToolset.files,
  'write_file': HermesToolset.files,
  'patch': HermesToolset.files,
  'search_files': HermesToolset.files,
  'vision_analyze': HermesToolset.media,
  'image_generate': HermesToolset.media,
  'text_to_speech': HermesToolset.media,
  'transcribe_audio': HermesToolset.media,
  'send_notification': HermesToolset.device,
  'reminder': HermesToolset.device,
  'tasks': HermesToolset.tasks,
  'terminal': HermesToolset.terminal,
  'process': HermesToolset.terminal,
};

/// Every tool name this registry knows, in toolset order.
final List<String> hermesToolNames = List.unmodifiable(_toolsets.keys);

/// The toolset [toolName] belongs to, or null for a name outside the
/// Hermes surface (for example an MCP or connector tool).
HermesToolset? toolsetOf(String toolName) => _toolsets[toolName];

/// Default schema per tool name. Builders cover session variants:
/// [buildDelegateTaskSchema], [buildExecuteCodeSchema] (add `terminal` when
/// an SSH computer is granted) and [buildImageGenerateSchema].
final Map<String, Map<String, dynamic>> hermesToolSchemas = Map.unmodifiable({
  for (final schema in <Map<String, dynamic>>[
    todoListToolSchema,
    clarifyToolSchema,
    buildDelegateTaskSchema(),
    buildExecuteCodeSchema(),
    cronjobToolSchema,
    memoryToolSchema,
    sessionSearchToolSchema,
    skillsListToolSchema,
    skillViewToolSchema,
    skillManageToolSchema,
    webSearchToolSchema,
    webExtractToolSchema,
    browserNavigateToolSchema,
    browserSnapshotToolSchema,
    browserClickToolSchema,
    browserTypeToolSchema,
    browserPressToolSchema,
    browserScrollToolSchema,
    browserBackToolSchema,
    browserVisionToolSchema,
    browserConsoleToolSchema,
    browserDialogToolSchema,
    browserGetImagesToolSchema,
    ...browserAdditionalToolSchemas.values,
    readFileToolSchema,
    writeFileToolSchema,
    patchToolSchema,
    searchFilesToolSchema,
    visionAnalyzeToolSchema,
    buildImageGenerateSchema(),
    textToSpeechToolSchema,
    transcribeAudioSchema,
    sendNotificationToolSchema,
    reminderToolSchema,
    tasksToolSchema,
    terminalToolSchema,
    processToolSchema,
  ])
    schema['name'] as String: schema,
});

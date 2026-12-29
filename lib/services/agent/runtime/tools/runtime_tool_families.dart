// SPDX-License-Identifier: MIT
import '../../../../features/agent/data/repositories/agent_workspace_repository.dart';
import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../services/mcp/mcp_http_client.dart';
import '../code/execute_code_tool.dart';
import '../delegation/delegation_tool.dart';
import '../contracts/tool_surface.dart';
import '../memory/memory_tool.dart';
import '../recall/session_search_tool.dart';
import '../skills/skill_tools.dart';
import '../schedule/cron_tool_family.dart';
import 'audio/audio_tool_family.dart';
import 'browser/browser_tool_family.dart';
import 'core/core_tool_family.dart';
import 'device/device_tool_family.dart';
import 'files/file_tool_family.dart';
import 'files/pdf_tool_family.dart';
import 'files/run_workspace_bridge.dart';
import 'media/document_tool_family.dart';
import 'media/media_tool_family.dart';
import 'remote/mcp_connector_tool_family.dart';
import 'remote/ssh_tool_family.dart';
import 'web/web_tool_family.dart';

/// Builds every shipped family against the same workspace and run file store.
List<RuntimeToolFamily> buildRuntimeToolFamilies({
  required WorkspaceFileStore Function() files,
  required AgentWorkspaceRepository runFiles,
  required List<AgentCapabilityDefinition> connectorDefinitions,
  required Future<List<McpTool>> Function(String serverId) listMcpTools,
  Future<List<McpTool>> Function(
    String serverId, {
    Future<void>? cancellationSignal,
  })?
  listMcpToolsWithCancellation,
  required bool codeAvailable,
  required bool Function() imageAvailable,
  required bool Function() speechAvailable,
}) {
  final bridge = RunWorkspaceBridge(runFiles: runFiles, store: files());
  return [
    const CoreRuntimeToolFamily(),
    const AudioRuntimeToolFamily(),
    FileToolFamily(pdfReadAvailable: codeAvailable),
    PdfToolFamily(codeAvailable),
    const RuntimeMemoryToolFamily(),
    const WebRuntimeToolFamily(),
    BrowserRuntimeToolFamily(files),
    MediaRuntimeToolFamily(
      files,
      runFiles,
      imageAvailable: imageAvailable,
      speechAvailable: speechAvailable,
    ),
    DocumentRuntimeToolFamily(files, runFiles),
    const DeviceRuntimeToolFamily(),
    SshToolFamily(files: files, bridge: bridge),
    McpConnectorToolFamily(
      connectorDefinitions: connectorDefinitions,
      files: files,
      runFiles: runFiles,
      bridge: bridge,
      listTools: listMcpTools,
      listToolsWithCancellation: listMcpToolsWithCancellation,
    ),
    const RuntimeSessionSearchToolFamily(),
    const RuntimeSkillToolFamily(),
    const DelegationRuntimeToolFamily(),
    const CronToolFamily(),
    CodeRuntimeToolFamily(codeAvailable),
  ];
}

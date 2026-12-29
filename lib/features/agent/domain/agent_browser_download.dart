// SPDX-License-Identifier: MIT
/// A browser download saved into an agent run's chat workspace.
class AgentBrowserDownloadedFile {
  const AgentBrowserDownloadedFile({
    required this.fileId,
    required this.name,
    required this.bytes,
  });

  final int fileId;
  final String name;
  final int bytes;

  Map<String, Object> toJson() => {
    'file_id': fileId,
    'name': name,
    'bytes': bytes,
  };
}

// SPDX-License-Identifier: MIT
/// Stock gateway commands and aliases, pinned to v2026.8.31.
const hermesStockCommands = <String>{
  'agents',
  'approvals',
  'approve',
  'background',
  'bg',
  'blueprint',
  'bp',
  'branch',
  'btw',
  'bundles',
  'codex-runtime',
  'codex_runtime',
  'commands',
  'compact',
  'compress',
  'context',
  'ctx',
  'curator',
  'debug',
  'deny',
  'diff',
  'egress',
  'fast',
  'footer',
  'fork',
  'goal',
  'hb',
  'heartbeat',
  'help',
  'init',
  'insights',
  'kanban',
  'learn',
  'loop',
  'memory',
  'moa',
  'model',
  'new',
  'pause',
  'personality',
  'platform',
  'proactive',
  'profile',
  'q',
  'queue',
  'reasoning',
  'refine',
  'reload-mcp',
  'reload-skills',
  'reload_mcp',
  'reload_skills',
  'reset',
  'restart',
  'resume',
  'retry',
  'rollback',
  'save',
  'sessions',
  'set-home',
  'sethome',
  'start',
  'status',
  'steer',
  'stop',
  'subgoal',
  'suggest',
  'suggestions',
  'tasks',
  'title',
  'topic',
  'topup',
  'undo',
  'update',
  'usage',
  'v',
  'version',
  'voice',
  'whoami',
  'yolo',
};

/// Treat spelling variants alike before deciding whether consent is needed.
bool isHermesStockCommand(String text) {
  final trimmed = text.trim();
  if (!trimmed.startsWith('/')) return false;
  final name = trimmed
      .substring(1)
      .split(RegExp(r'\s'))
      .first
      // Stock accepts a Telegram-style `/command@bot` form; the suffix must
      // not let a built-in command skip the confirmation.
      .split('@')
      .first
      .toLowerCase()
      .replaceAll('_', '-');
  return hermesStockCommands.any(
    (command) => command.replaceAll('_', '-') == name,
  );
}

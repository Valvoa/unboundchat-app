/// Terminal tool schemas: terminal and process.
///
/// Hermes: tools/terminal_tool.py `TERMINAL_SCHEMA` /
/// `TERMINAL_TOOL_DESCRIPTION` and tools/process_registry.py
/// `PROCESS_SCHEMA`, with Hermes' SSH-backend semantics: both tools exist
/// only when the chat has a granted SSH computer and run there, never on the
/// device. Several computers can be granted to one chat
/// (`SshAuthorityService.grantedTargets`), so both take an optional `target`.
library;

/// Shared `target` parameter for terminal and process.
const Map<String, dynamic> _target = {
  'type': 'string',
  'description':
      'Which granted computer to use, by the name listed in your environment '
      'section. Required only when more than one computer is granted.',
};

/// Hermes: tools/terminal_tool.py `TERMINAL_SCHEMA`.
///
/// Adapted to the SSH target:
/// - Commands run on the user's computer, not on the device, and the file
///   tools cannot reach that computer — so Hermes' "Do NOT use cat/head/tail
///   (use read_file)…" steer is reversed into "use terminal for files on
///   the computer".
/// - Each call is a fresh SSH exec: cwd and exported variables do not
///   persist between calls (Hermes' local shell keeps them), so the
///   persistence and "trust the result's cwd" sentences are replaced.
/// - Output is truncated, not spilled to a file.
/// - Background jobs are detached on the computer; `pty`, `notify`,
///   `heartbeat` and `persist_on_release` are dropped (no PTY or live
///   notification channel over the SSH job API, and detached jobs already
///   outlive the chat). Timeout: default 90 s, foreground max 300 s (the
///   SSH exec limits) instead of 180/600, with no silent promotion to a
///   background job.
const Map<String, dynamic> terminalToolSchema = {
  'name': 'terminal',
  'description':
      "Execute shell commands on the user's computer over SSH. The granted "
      'computers are listed in your environment section — write commands '
      "for THAT computer's platform. Commands run on the computer, NOT on "
      'this device: the file tools (read_file, write_file, patch, '
      "search_files) cannot reach the computer's files, so use terminal for "
      'those. Each call starts a fresh shell: cd and exported variables do '
      'not carry over, so chain them in one command (cd app && make) or use '
      'workdir.\n'
      '\n'
      'Reserve terminal for: builds, installs, git, processes, scripts, '
      'network, package managers — anything that needs a shell on the '
      'computer. Output is auto-truncated — never pipe through tail/head to '
      'shorten it.\n'
      '\n'
      'Foreground (default): returns INSTANTLY when the command finishes, '
      'even with a high timeout — set timeout generously for long builds and '
      'fixed waits.\n'
      'Background: set background=true (returns a session_id) only for '
      'commands that must keep running independently after this tool call '
      'returns; background jobs are detached on the computer and keep '
      'running after this conversation unless you kill them. Do not start '
      'sleep, timers, cooldowns, delays, or polling loops with '
      'background=true — to wait a fixed time, run the wait as a normal '
      'foreground command with a high enough timeout. After starting a '
      'server, verify readiness with a health check in a separate call (no '
      'blind sleep loops); manage with process(action="poll"/"wait").',
  'parameters': {
    'type': 'object',
    'properties': {
      'command': {
        'type': 'string',
        'description': 'The shell command to execute',
      },
      'background': {
        'type': 'boolean',
        'description':
            'Run in the background, returning a session_id. Use for builds, '
            'test suites, servers and anything that may run longer than the '
            'foreground limit. Short commands: prefer foreground with a '
            'generous timeout.',
        'default': false,
      },
      'timeout': {
        'type': 'integer',
        'description':
            'Max seconds to wait (default: 90, foreground max: 300). Returns '
            'INSTANTLY when command finishes — set high for long tasks, you '
            "won't wait unnecessarily. For anything longer, use "
            'background=true and process(action="wait").',
        'minimum': 1,
        'maximum': 300,
      },
      'workdir': {
        'type': 'string',
        'description':
            'Working directory for this command (absolute path on the '
            "computer). Defaults to the SSH account's home directory.",
      },
      'target': _target,
    },
    'required': ['command'],
  },
};

/// Hermes: tools/process_registry.py `PROCESS_SCHEMA`.
///
/// Adapted: name `process` (Hermes registers `process_manage`; its terminal
/// description already says `process(action=...)`); actions limited to what
/// detached SSH jobs support — `write`, `submit`, `close` (stdin) and
/// `handoff` (subagent process ownership) are dropped; Hermes' retention
/// sentence (7 days, 64 results per profile) and "any unique prefix works"
/// are dropped because the SSH job log on the computer is the record.
/// `offset` and `limit` are bytes, not lines: they map to the SSH job
/// status byte offset and `tail_bytes` page size.
const Map<String, dynamic> processToolSchema = {
  'name': 'process',
  'description':
      'Poll, wait on, or kill background terminal processes (from '
      "terminal(background=true)) on the user's computer. list: background "
      'processes started from this chat. poll: status + one page of the '
      'saved job log. log: one page of the saved job log. wait: block until '
      'exit or timeout, then status + one page. kill: terminate. A page is '
      'by default the last 4096 bytes of the saved job log; use offset and '
      'limit to read other pages. Interactive shells: poll, log and wait '
      'return the output received since the previous read, up to 64 KiB, '
      'with truncated=true when later output was dropped; they have no '
      'pages and wait does not wait for the shell to exit.',
  'parameters': {
    'type': 'object',
    'properties': {
      'action': {
        'type': 'string',
        'enum': ['list', 'poll', 'log', 'wait', 'kill'],
      },
      'session_id': {
        'type': 'string',
        'description':
            "From terminal background output. Required except for 'list'.",
      },
      'timeout': {
        'type': 'integer',
        'description': "Max seconds for 'wait'.",
        'minimum': 1,
      },
      'offset': {
        'type': 'integer',
        'description':
            'Background jobs only. Offset in bytes from 0 into the saved job '
            'log; the page is read forward from it. Pass next_offset from '
            'the previous result to read the next page.',
      },
      'limit': {
        'type': 'integer',
        'description':
            'Background jobs only. Page size in bytes (default 4096, at '
            'most 65536). Without offset, returns the last limit bytes.',
        'minimum': 1,
        'maximum': 65536,
      },
      'target': _target,
    },
    'required': ['action'],
  },
};

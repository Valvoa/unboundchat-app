/// Core agent tool schemas: todo_list, clarify, delegate_task, execute_code
/// and cronjob.
///
/// OpenAI function-style maps (`name`, `description`, `parameters`) ported
/// from Hermes Agent. Descriptions are verbatim unless a comment says what
/// changed and why. Schemas Hermes renders per session (delegation limits,
/// the execute_code tool list) have builders; the `const` maps are the
/// defaults the registry advertises.
library;

/// Hermes: tools/todo_tool.py `TODO_SCHEMA` (verbatim).
const Map<String, dynamic> todoListToolSchema = {
  'name': 'todo_list',
  'description':
      'Track a task list for multi-step work (3+ steps). Use for complex '
      'tasks with 3+ steps or when the user provides multiple tasks. For '
      "'all N items' tasks, enumerate every instance as its own checklist "
      'item so none are silently dropped. Call with no parameters to read '
      'the current list.\n'
      'List order is priority. Only ONE item in_progress at a time. Break '
      'large phases into subtasks via parent. Mark an item completed only '
      'after the work is verified done, never based on intent. If '
      'something fails, cancel it and add a revised item. Always returns '
      'the full current list.',
  'parameters': {
    'type': 'object',
    'properties': {
      'todos': {
        'type': 'array',
        'description': 'Task items to write.',
        'items': {
          'type': 'object',
          'properties': {
            'id': {'type': 'string'},
            'content': {'type': 'string', 'description': 'Task description'},
            'status': {
              'type': 'string',
              'enum': ['pending', 'in_progress', 'completed', 'cancelled'],
            },
            'parent': {
              'type': 'string',
              'description':
                  'Optional id of another item, making this a nested '
                  'subtask. Omit for top-level.',
            },
          },
          'required': ['id', 'content', 'status'],
        },
      },
      'merge': {
        'type': 'boolean',
        'description':
            'true: update existing items by id, add new ones. false '
            '(default): replace the entire list with a fresh plan.',
        'default': false,
      },
    },
    'required': <String>[],
  },
};

/// Hermes: tools/clarify_tool.py `CLARIFY_SCHEMA` (MAX_QUESTIONS = 5,
/// MAX_CHOICES = 4).
///
/// Adapted: the last clause said dangerous-command confirmation is handled
/// by "the terminal tool"; here the app's permission prompts handle every
/// confirmation, and there is often no terminal at all.
const Map<String, dynamic> clarifyToolSchema = {
  'name': 'clarify',
  'description':
      'Ask the user one or more questions when you need a decision, '
      'clarification, or feedback before proceeding. Pass every question '
      'in `questions` (1-5 entries) — a single question is a one-entry '
      'array, and several INDEPENDENT questions belong in ONE call (one '
      'form beats a chain of clarify calls; if one answer would change '
      'another question, ask separately). Per question: single-select (up '
      'to 4 choices — put your recommended option FIRST, the UI marks it '
      "'(Recommended)' and auto-appends an 'Other' free-text row), "
      'multi-select (multi_select=true), or open-ended (omit choices). '
      'Options go ONLY in `choices`, never enumerated inside the question '
      'text (choices render as pickable rows; options written into the '
      "question are dead prose the user can't click). Result: {responses: "
      '[...]} in question order (plus timed_out=true, and a notice saying '
      'why, if the user stopped part-way or the prompt could not be '
      "delivered). Prefer deciding low-stakes questions yourself; don't "
      "use this for action confirmation (the app's permission prompts "
      'handle that).',
  'parameters': {
    'type': 'object',
    'properties': {
      'questions': {
        'type': 'array',
        'minItems': 1,
        'maxItems': 5,
        'description':
            'The question(s). Each: question text (options excluded), '
            'optional choices (recommended first; omit for free-text), '
            'optional multi_select. Responses come back in question order '
            'with the question text echoed.',
        'items': {
          'type': 'object',
          'properties': {
            'question': {'type': 'string'},
            'choices': {
              'type': 'array',
              'items': {'type': 'string'},
              'maxItems': 4,
            },
            'multi_select': {'type': 'boolean'},
          },
          'required': ['question'],
        },
      },
    },
    'required': ['questions'],
  },
};

/// Default concurrent children per delegate_task call on phones (plan: 3).
const int defaultMaxConcurrentChildren = 3;

/// Hermes: tools/delegate_tool.py `DELEGATE_TASK_SCHEMA`,
/// `_build_top_level_description`, `_DESCRIPTION_HEAD` / `_DESCRIPTION_TAIL`
/// and `_build_tasks_param_description`.
///
/// Adapted:
/// - Children get their own conversation and toolset; the "terminal
///   session" Hermes also gives each child does not exist here.
/// - Delivery: with [backgroundDelivery] false (the default) the call joins
///   its children and returns their results in the tool result, which is
///   Hermes' behaviour for sessions without a later-result consumer; the
///   list/steer/stop `action`, `subagent_id` and `message` controls only
///   make sense while children run in the background, so they appear only
///   with [backgroundDelivery] true, together with Hermes' background
///   wording.
/// - "cronjob or terminal(background=True, notify=True); /stop, /new, or
///   process exit halts…" → "cronjob; stopping the run halts…", since the
///   terminal may not exist and the app has a Stop control, not slash
///   commands.
/// - `delegation.max_concurrent_children`, `delegation.provider/model` and
///   `config.yaml` are gone: the limit is a parameter and children use the
///   parent's model. The Hermes `group` field (independent completions) is
///   dropped; image inputs name workspace paths.
Map<String, dynamic> buildDelegateTaskSchema({
  int maxConcurrentChildren = defaultMaxConcurrentChildren,
  bool backgroundDelivery = false,
}) {
  final delivery = backgroundDelivery
      ? 'Runs in the background: dispatch returns at once and results '
            're-enter as a new message when subagents finish (one message per '
            'call). Background results are delivered only BETWEEN your turns: '
            'finish whatever does not depend on them, then give a one-line '
            'status and END YOUR TURN. Never wait or poll for a child. While '
            'children run, `action` (list/steer/stop) controls them live.\n\n'
      : 'This session joins parallel children and returns their results in '
            'this tool call.\n\n';
  final description =
      'Spawn subagents in isolated contexts; each gets its own conversation '
      'and toolset, and only its final summary returns to you. Pass every '
      'task in `tasks` — one entry spawns one subagent, several run in '
      'parallel (limit in the tasks description).\n\n'
      'Call shape: {"tasks":[{"goal":"Research question",'
      '"context":"Background and constraints"}]}. '
      '`tasks` is a JSON array of plain objects. Send the array directly, '
      'not a JSON-encoded string or a wrapper object.\n\n'
      '$delivery'
      'USE FOR: reasoning-heavy subtasks, work that would flood your '
      'context, or independent parallel workstreams.\n'
      'DO NOT USE FOR (use these instead):\n'
      '- Mechanical multi-step work with no reasoning needed -> '
      'execute_code\n'
      '- A single tool call -> call the tool directly\n'
      '- Tasks needing user interaction -> subagents cannot ask questions\n'
      '- Durable work that must survive this session -> cronjob; stopping '
      'the run halts running subagents (whole tree); each returns an '
      "'interrupted' completion with partial output.\n\n"
      'RULES:\n'
      '- Children know nothing of this conversation: pass everything needed '
      "via 'context', including any required output language, tone, or "
      'style (e.g. "respond in Chinese").\n'
      '- Child summaries are SELF-REPORTS, not verified facts: a child '
      'claiming "uploaded successfully" or "file written" may be wrong. For '
      'external side effects (uploads, remote writes, publishing), require '
      'a verifiable handle (URL, ID, absolute path) and verify it yourself '
      'before telling the user the operation succeeded.\n'
      '- Children cannot close tracked work: a child asked to close it '
      'returns findings instead; the parent applies the transition.\n'
      '- Children cannot call delegate_task, clarify, memory, or cronjob.\n'
      '- Children use the same model as you.';
  final properties = <String, dynamic>{
    'tasks': {
      'type': 'array',
      'minItems': 1,
      'items': {
        'type': 'object',
        'properties': {
          'goal': {
            'type': 'string',
            'description':
                'What this subagent should accomplish. Be specific and '
                'self-contained — it knows nothing about your conversation '
                'history.',
          },
          'context': {
            'type': 'string',
            'description':
                'Background THIS child needs: file paths, error messages, '
                'constraints. Each child sees only its own context — repeat '
                'shared background in every task that needs it.',
          },
          'output_schema': {
            'type': 'object',
            'description':
                "Optional JSON Schema this child's final answer must "
                'validate against (told to the child up front; parent '
                'validates with one bounded correction retry; result gains '
                'schema_valid, plus schema_errors on failure — the child\'s '
                'raw text is still returned as summary, never discarded). '
                'Keep it forgiving — require only fields you will read.',
          },
          'images': {
            'type': 'array',
            'items': {'type': 'string'},
            'description':
                'Optional images this child must SEE (max 8): workspace file '
                'paths (/chat/...) or http(s) URLs — e.g. a screenshot the '
                'user sent, a design mock, a chart. Vision-capable children '
                'receive the pixels on their first turn; non-vision children '
                'get path hints for vision_analyze. Text files do NOT belong '
                "here — put paths in 'context' instead.",
          },
        },
        'required': ['goal'],
      },
      'description':
          'The task(s), up to $maxConcurrentChildren in parallel. Each entry '
          'spawns one subagent with isolated context; a single task is a '
          'one-entry array. Required when spawning.',
    },
    if (backgroundDelivery) ...{
      'action': {
        'type': 'string',
        'enum': ['spawn', 'list', 'steer', 'stop'],
        'description':
            "Default 'spawn'. Live control of running children: 'list' = "
            "ids/goals/status/transcripts; 'steer' = queue course-correction "
            "text into one child (subagent_id + message) without stopping it; "
            "'stop' = end one child early (subagent_id; partial result still "
            'returns). Control actions return immediately; goal/tasks are '
            'ignored unless spawning.',
      },
      'subagent_id': {
        'type': 'string',
        'description':
            "Target for action='steer'/'stop' (ids from the spawn response or "
            "action='list').",
      },
      'message': {
        'type': 'string',
        'description':
            "For action='steer': the course correction, appended to the "
            "child's next tool result mid-run. Be directive and specific.",
      },
    },
  };
  return {
    'name': 'delegate_task',
    'description': description,
    'parameters': {
      'type': 'object',
      'properties': properties,
      'required': backgroundDelivery ? <String>[] : ['tasks'],
    },
  };
}

/// Tools the execute_code bridge may expose, in Hermes' canonical display
/// order (tools/code_execution_tool.py `_TOOL_DOC_LINES`).
const List<String> executeCodeSandboxToolOrder = [
  'web_search',
  'web_extract',
  'read_file',
  'write_file',
  'search_files',
  'patch',
  'terminal',
];

/// The bridge tools available when no SSH computer is granted.
const Set<String> defaultExecuteCodeSandboxTools = {
  'web_search',
  'web_extract',
  'read_file',
  'write_file',
  'search_files',
  'patch',
};

/// Hermes: tools/code_execution_tool.py `_TOOL_DOC_LINES`, rewritten as
/// JavaScript signatures. Return shapes are Hermes' so skills written for
/// Hermes keep working; the tool adapters must return these shapes.
const Map<String, String> _executeCodeToolDocs = {
  'web_search':
      '  tools.web_search({query, limit = 5}) -> object\n'
      '    Returns {data: {web: [{url, title, description}, ...]}}',
  'web_extract':
      '  tools.web_extract({urls, char_limit}) -> object\n'
      '    Returns {results: [{url, title, content, error}, ...]} where '
      'content is markdown.\n'
      '    No LLM summarization. Pages over char_limit (default 15000) are '
      'head+tail truncated; the full text is saved to a file (path in the '
      'content footer).',
  'read_file':
      '  tools.read_file({path, offset = 1, limit = 2000}) -> object\n'
      '    Lines are 1-indexed. Returns {content: "...", total_lines: N}',
  'write_file':
      '  tools.write_file({path, content}) -> object\n'
      '    Always overwrites the entire file.',
  'search_files':
      '  tools.search_files({pattern, target = "content", path = "/chat", '
      'file_glob, limit = 50, order = "discovery"}) -> object\n'
      '    target: "content" (search inside files) or "files" (find files by '
      'name). Returns {matches: [...]}',
  'patch':
      '  tools.patch({path, old_string, new_string, replace_all = false}) '
      '-> object\n'
      '    Replaces old_string with new_string in the file.',
  'terminal':
      '  tools.terminal({command, timeout, workdir, target}) -> object\n'
      "    Runs on the user's computer over SSH. Foreground only (no "
      'background). Returns {output: "...", exit_code: N}',
};

/// Hermes: tools/code_execution_tool.py `build_execute_code_schema`.
///
/// Lists only [enabledSandboxTools] (unknown names are ignored), so a tool
/// the session lacks never appears and the model never tries it.
///
/// Adapted: Python became JavaScript — tools are async functions on a
/// `tools` object taking one argument object, and only `console.log` output
/// returns. The sandbox is fresh per call and network-free, so Hermes'
/// persistent-kernel paragraph, its `reset` parameter, the venv/working
/// directory note and the `hermes_tools` helper imports are gone; a note on
/// persisting data through /chat and on the missing network replaces them.
/// Hermes' "the FULL text is auto-saved to a file" is not promised because
/// the sandbox only keeps the head and tail. [helpersNote] lets the
/// execute_code lane document its standard library without editing this
/// text.
Map<String, dynamic> buildExecuteCodeSchema({
  Set<String> enabledSandboxTools = defaultExecuteCodeSandboxTools,
  String? helpersNote,
}) {
  final enabled = [
    for (final name in executeCodeSandboxToolOrder)
      if (enabledSandboxTools.contains(name)) name,
  ];
  final toolLines = enabled
      .map((name) => _executeCodeToolDocs[name])
      .join('\n');
  final example = enabled.contains('web_search')
      ? 'web_search'
      : (enabled.isEmpty ? 'read_file' : enabled.first);
  final helpers =
      helpersNote?.trim() ??
      'SheetJS XLSX is available in execute_code for .xlsx workbooks. '
          'Use tools.read_file({path, encoding: "base64"}) to read bytes and '
          'tools.write_file({path, content_base64}) to save bytes.';
  final description =
      'Run JavaScript for deterministic processing of large inputs, even '
      'from one tool call, or for branching and loops across tools. Read '
      'the required source ranges, compute or filter locally, then print '
      'compact derived results with source paths and ranges. Use normal '
      'tool calls for small single calls, evidence you must reason over in '
      'full, or anything needing user interaction.\n\n'
      'Each call runs in a fresh, network-free sandbox: nothing persists '
      'between execute_code calls. File writes still require permission; '
      'use only an allowed destination with tools.write_file. If no scratch '
      'destination is allowed, keep intermediate work in one call and print '
      'compact results for later calls. Required source evidence must still '
      'be read in full. There is no fetch or '
      'XMLHttpRequest — reach the web through the web tools below.\n\n'
      'Available as async functions on the `tools` object (await each call; '
      'the argument is one object):\n\n'
      '$toolLines\n\n'
      'Limits: 30-second default cell timeout. For heavier cells, set '
      'timeout_seconds (integer, clamped to 5–300 seconds). The limit includes '
      'time spent in tool calls; approval waits pause it. Total wall time, '
      'including waits, is capped at 300 seconds. A timeout '
      'stops only that cell; you can continue with another call. '
      'Max 50 tool calls per call. Only printed '
      'output (console.log) returns to you; output over 50KB is cut to its '
      'head and tail. File paths are workspace paths (/chat, /project, '
      '/home).'
      '${helpers.isEmpty ? '' : '\n\n$helpers'}';
  return {
    'name': 'execute_code',
    'description': description,
    'parameters': {
      'type': 'object',
      'properties': {
        'timeout_seconds': {
          'type': 'integer',
          'description':
              'Cell time limit in seconds; defaults to 30, clamped to 5–300.',
        },
        'code': {
          'type': 'string',
          'description':
              'JavaScript to execute. Call tools with '
              '`await tools.$example({...})` and print your final result '
              'with console.log.',
        },
      },
      'required': ['code'],
    },
  };
}

/// Hermes: tools/cronjob_tools.py `CRONJOB_SCHEMA`.
///
/// Adapted:
/// - Name `cronjob` (Hermes registers `cronjob_manage`; its own prompts and
///   skills say `cronjob`, and the lane's tool list uses that name).
/// - Delivery is fixed: every run posts into this chat and raises a
///   notification, so Hermes' `deliver` platform grammar, `failure_deliver`,
///   `attach_to_session` and the messaging-gateway wording are gone.
/// - `script` is inline JavaScript run in the execute_code sandbox each tick
///   (Hermes: a .sh/.py path under HERMES_HOME); with `no_agent` the script
///   IS the job, so script-only jobs make zero model calls.
/// - Dropped: `monitor` (URL/script change detector), `workdir` (no local
///   filesystem cwd) and `pinned` (model pinning is a user setting here).
///   "`hermes model`" became "this chat's model".
/// - The "in 30m … use this for 'remind me in N minutes'" hint now points
///   plain reminders at the `reminder` tool, which fires even when the app
///   is closed and needs no model call.
const Map<String, dynamic> cronjobToolSchema = {
  'name': 'cronjob',
  'description':
      "Manage scheduled cron jobs: action='create' schedules a job from a "
      "prompt and/or skills; 'list' inspects jobs; "
      "'update'/'pause'/'resume'/'remove' manage one by job_id (always list "
      "first — never guess job IDs); 'run' fires a job immediately in the "
      'BACKGROUND (returns a handle at once, outcome re-enters the '
      'conversation when done — do not wait or poll; optional \'prompt\' '
      'adds transient context for that fire only).\n\n'
      'Jobs run in a fresh session with no current-chat context, so prompts '
      "must be self-contained, and the agent's FINAL RESPONSE is what gets "
      'delivered — into this chat and as a notification. Cron runs are '
      "autonomous and cannot ask questions. Jobs run on this chat's model. "
      'Prefer updating an existing job over creating near-duplicates. For a '
      'plain reminder with no work to do, use the reminder tool instead.',
  'parameters': {
    'type': 'object',
    'properties': {
      'paused': {
        'type': 'boolean',
        'description':
            'Create only: persist disabled atomically. Resume to schedule; '
            'explicit run remains available. Default false.',
      },
      'paused_reason': {
        'type': 'string',
        'description': 'Create only: auditable reason; requires paused=true.',
      },
      'action': {
        'type': 'string',
        'description':
            'One of: create, list, update, pause, resume, remove, run. When '
            "action=create, the 'schedule' and 'prompt' fields are REQUIRED "
            "(a no_agent job needs 'script' instead of 'prompt').",
      },
      'job_id': {
        'type': 'string',
        'description': 'Required for update/pause/resume/remove/run.',
      },
      'prompt': {
        'type': 'string',
        'description':
            'For create: the full self-contained prompt (paired with any '
            'skills as the task instruction). For run: optional transient '
            'context for that single fire (never persisted).',
      },
      'schedule': {
        'type': 'string',
        'description':
            "REQUIRED for create. Schedule forms: (1) recurring interval — "
            "'30m', 'every 2h', 'every hour' (EVERY 30 minutes / 2 hours / "
            'hour, forever by default); (2) explicit one-shot by duration — '
            "'in 30m', 'in 2h' (fires ONCE that far from now — do NOT "
            'hand-compute an absolute timestamp); (3) natural day/time — '
            "'every monday 9am', 'weekdays at 9am', 'every day at 9am' "
            "(recurring weekly/daily); (4) cron syntax — '0 9 * * *' (daily "
            "9am); (5) absolute one-shot — ISO timestamp "
            "'2026-06-01T09:00:00'.",
      },
      'name': {'type': 'string', 'description': 'Optional human-friendly name'},
      'repeat': {
        'type': 'integer',
        'description':
            'Optional repeat count. Omit for defaults (once for one-shot, '
            'forever for recurring).',
      },
      'skills': {
        'type': 'array',
        'items': {'type': 'string'},
        'description':
            'Optional ordered skill names loaded before the cron prompt. On '
            'update, [] clears.',
      },
      'script': {
        'type': 'string',
        'description':
            'Optional JavaScript run each tick in the execute_code sandbox; '
            "its printed output is injected into the agent's prompt as "
            'context (with no_agent=true the script IS the job). On update, '
            "'' clears.",
      },
      'no_agent': {
        'type': 'boolean',
        'default': false,
        'description':
            'True = no LLM: the scheduler runs `script` (required) on '
            'schedule and delivers its printed output verbatim; empty output '
            'sends nothing (watchdog pattern). Use for script-only pings '
            'with fixed output; keep False for anything needing reasoning.',
      },
      'context_from': {
        'type': 'array',
        'items': {'type': 'string'},
        'description':
            'Optional job ID(s) whose most recent completed output is '
            'injected as context each run — chains jobs (A collects, B '
            "processes). For a job's OWN previous output prefer "
            '`continuity`. On update, [] clears.',
      },
      'continuity': {
        'type': 'boolean',
        'description':
            "True = each run sees the job's own previous output, so it can "
            'dedupe and continue where it left off (scouts, monitors, '
            'incremental digests). Default false. On update, false turns it '
            'off.',
      },
      'enabled_toolsets': {
        'type': 'array',
        'items': {'type': 'string'},
        'description':
            "Optional toolset names to restrict the job's agent to (e.g. "
            '["web", "files"]) — cuts token overhead. Infer from the prompt. '
            'Omit for all default tools. On update, [] clears.',
      },
    },
    'required': ['action'],
  },
};

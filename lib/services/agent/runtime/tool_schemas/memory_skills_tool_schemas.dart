/// Memory, recall and skill tool schemas: memory, session_search,
/// skills_list, skill_view and skill_manage.
///
/// Ported from Hermes Agent; descriptions are verbatim unless a comment says
/// what changed and why.
library;

/// Hermes: tools/memory_tool.py `MEMORY_SCHEMA` (verbatim).
///
/// When only one store is enabled the tool adapter narrows `target` the way
/// Hermes' `_build_memory_schema_overrides` does; this is the two-store
/// default.
const Map<String, dynamic> memoryToolSchema = {
  'name': 'memory',
  'description':
      'Save durable facts to persistent memory that survive across '
      'sessions. Memory is injected into every future turn, so keep entries '
      'compact and high-signal.\n'
      '\n'
      "HOW: make ALL your changes in ONE call via an 'operations' array "
      '(each item: {action, content?, old_text?}). The batch applies '
      'atomically and the char limit is checked only on the FINAL result — '
      'so a single call can remove/replace stale entries to free room AND '
      'add new ones, even when an add alone would overflow. The response '
      'reports current/limit chars and confirms completion; one batch call '
      "finishes the update, so don't repeat it. Use the bare "
      'action/content/old_text fields only for a single lone change.\n'
      '\n'
      'WHEN: only for facts that apply to EVERY session regardless of task: '
      'who the user is, stable environment facts, standing conventions with '
      'no task home. Anything learned while doing a task (procedures, '
      "pitfalls, and the user's preferences and corrections for that kind "
      "of work) belongs in the task's skill via skill_manage, where it "
      'loads only when relevant; memory is injected into every turn and '
      'must stay small.\n'
      '\n'
      'IF FULL: an add is rejected with the current entries shown. Reissue '
      'as ONE batch that removes or shortens enough stale entries and adds '
      'the new one together.\n'
      '\n'
      "TARGETS: 'user' = who the user is (name, role, preferences, style). "
      "'memory' = your notes (environment, conventions, tool quirks, "
      'lessons).\n'
      '\n'
      'SKIP: trivial/obvious info, easily re-discovered facts, raw data '
      'dumps, task progress, completed-work logs, temporary TODO state (use '
      'session_search for those). Reusable procedures belong in a skill, not '
      'memory.',
  'parameters': {
    'type': 'object',
    'properties': {
      'action': {
        'type': 'string',
        'enum': ['add', 'replace', 'remove'],
        'description':
            "The action to perform (single-op shape). Omit when using "
            "'operations'.",
      },
      'target': {
        'type': 'string',
        'enum': ['memory', 'user'],
        'description':
            "Which memory store: 'memory' for personal notes, 'user' for "
            'user profile.',
      },
      'content': {
        'type': 'string',
        'description':
            "The entry content. Required for 'add' and 'replace'. For "
            "'replace' it is the COMPLETE new entry text: the whole matched "
            'entry is overwritten, so include everything you want to keep. '
            "Alias: 'new_text' is also accepted (same full-entry meaning).",
      },
      'old_text': {
        'type': 'string',
        'description':
            "REQUIRED for 'replace' and 'remove' (single-op shape): a short "
            'unique substring IDENTIFYING the existing entry to modify -- it '
            "locates the entry, it is not spliced out. Omit only for 'add'.",
      },
      'new_text': {
        'type': 'string',
        'description':
            "Alias for 'content' (single-op shape): the COMPLETE new entry "
            "for 'replace', not a patch of old_text. If both are set, "
            "'content' wins.",
      },
      'operations': {
        'type': 'array',
        'description':
            'Batch shape: a list of operations applied atomically in one call '
            'against the final char budget. Preferred when making multiple '
            'changes or consolidating to make room. Each item is {action, '
            'content?, old_text?}.',
        'items': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': ['add', 'replace', 'remove'],
            },
            'content': {
              'type': 'string',
              'description':
                  'Entry content for add/replace. For replace, the COMPLETE '
                  'new entry (whole entry is overwritten). Alias: '
                  "'new_text'.",
            },
            'new_text': {
              'type': 'string',
              'description': "Alias for 'content' in a batch op.",
            },
            'old_text': {
              'type': 'string',
              'description':
                  'Substring identifying the entry for replace/remove.',
            },
          },
          'required': ['action'],
        },
      },
    },
    'required': ['target'],
  },
};

/// Hermes: tools/session_search_tool.py `SESSION_SEARCH_SCHEMA`.
///
/// Adapted: "old Hermes sessions (FTS5)" → past UnboundChat chats (each chat
/// is one session); the `@session:<profile>/<id>` link resolution, the
/// "write its `link` value verbatim" instruction and the `profile`
/// parameter are dropped (no profiles, no session links); `role_filter`
/// offers only user/assistant because tool output is not indexed here.
const Map<String, dynamic> sessionSearchToolSchema = {
  'name': 'session_search',
  'description':
      'Recall past conversations: search or read old sessions (each '
      'UnboundChat chat is one session), or scroll inside one. Four shapes, '
      'picked by args: `query` = discovery (top-N matching sessions, top '
      'result fully hydrated); `session_id` + `around_message_id` = scroll '
      '(window of messages around an anchor); `session_id` alone = read a '
      'whole session; no args = browse recent sessions. Results are actual '
      'stored messages, no LLM. Searches conversation history ONLY — when '
      'the user gave a direct source (URL, file, contact, live system), '
      "inspect that first; never conclude 'not found' from history alone. "
      "Use for questions about past conversations: 'what did we do about "
      "X', 'where did we leave Y'.",
  'parameters': {
    'type': 'object',
    'properties': {
      'query': {
        'type': 'string',
        'description':
            'Search query (discovery shape). Keywords, phrases, or boolean '
            'expressions to find in past sessions. Omit to browse recent '
            'sessions. Ignored when session_id + around_message_id are set '
            '(scroll shape).',
      },
      'limit': {
        'type': 'integer',
        'description':
            'Discovery shape only. Max sessions to return (default 3, max '
            '10). Bump to 5–10 when the topic likely spans several sessions '
            'and you want to pick the right one to scroll into.',
        'default': 3,
      },
      'sort': {
        'type': 'string',
        'enum': ['newest', 'oldest'],
        'description':
            'Discovery shape only. Temporal bias on top of full-text '
            "ranking: omit for relevance-only (exploratory recall), 'newest' "
            'for "where did we leave X", \'oldest\' for "how did X start".',
      },
      'detail': {
        'type': 'string',
        'enum': ['adaptive', 'full'],
        'description':
            "Discovery shape only. 'adaptive' (default) fully hydrates the "
            'top-ranked result and returns only the exact anchor message for '
            "lower-ranked results. 'full' returns bookends and the complete "
            'anchored window for every result.',
        'default': 'adaptive',
      },
      'after': {
        'type': 'string',
        'description':
            'Discovery shape only. Inclusive lower bound on session start '
            'time. ISO date/datetime (e.g. 2026-06-01) or relative duration '
            '(7d, 24h, 2w = within the last N). Use only when the user names '
            'a time frame. sort is a ranking bias, not a bound.',
      },
      'before': {
        'type': 'string',
        'description':
            'Discovery shape only. Exclusive upper bound on session start '
            'time. ISO date/datetime (a date-only value is midnight UTC that '
            'day) or relative duration (7d = older than a week). Use only '
            'when the user names a time frame.',
      },
      'exclude_session_ids': {
        'type': 'array',
        'items': {'type': 'string'},
        'description':
            'Discovery shape only. Session ids already inspected this task. '
            'Those sessions and their lineage are omitted so a later query '
            'explores instead of repeating the same hit. Cap 20.',
      },
      'session_id': {
        'type': 'string',
        'description':
            'Scroll shape. Session to read inside. Use the session_id '
            'returned from a prior discovery call. Must be paired with '
            'around_message_id.',
      },
      'around_message_id': {
        'type': 'integer',
        'description':
            'Scroll shape. Message id to center the window on — use '
            'match_message_id from a discovery result, or any id from a prior '
            'window.',
      },
      'window': {
        'type': 'integer',
        'description':
            'Scroll shape only. Messages to return on each side of the anchor '
            '(anchor itself always included). Clamped to [1, 20]. Default 5.',
        'default': 5,
      },
      'role_filter': {
        'type': 'string',
        'description':
            "Optional. Comma-separated roles to include: 'user', "
            "'assistant', or 'user,assistant' (the default).",
      },
    },
    'required': <String>[],
  },
};

/// Hermes: tools/skills_tool.py `SKILLS_LIST_SCHEMA` (verbatim).
const Map<String, dynamic> skillsListToolSchema = {
  'name': 'skills_list',
  'description':
      'List available skills (name + description). Use skill_view(name) to '
      'load full content.',
  'parameters': {
    'type': 'object',
    'properties': {
      'category': {
        'type': 'string',
        'description': 'Optional category filter to narrow results',
      },
    },
    'required': <String>[],
  },
};

/// Hermes: tools/skills_tool.py `SKILL_VIEW_SCHEMA`.
///
/// Adapted: the `name` description drops the "plugin:skill" qualified form
/// (there are no skill plugins here).
const Map<String, dynamic> skillViewToolSchema = {
  'name': 'skill_view',
  'description':
      'Skills allow for loading information about specific tasks and '
      'workflows, as well as scripts and templates. Load a skill\'s full '
      'content or access its linked files (references, templates, scripts). '
      "First call returns SKILL.md content plus a 'linked_files' dict "
      'showing available references/templates/scripts. To access those, '
      'call again with file_path parameter.',
  'parameters': {
    'type': 'object',
    'properties': {
      'name': {
        'type': 'string',
        'description':
            'The skill name (use skills_list to see available skills).',
      },
      'file_path': {
        'type': 'string',
        'description':
            "OPTIONAL: Path to a linked file within the skill (e.g., "
            "'references/api.md', 'templates/config.yaml', "
            "'scripts/validate.py'). Omit to get the main SKILL.md content.",
      },
    },
    'required': ['name'],
  },
};

/// Hermes: tools/skill_manager_tool.py `SKILL_MANAGE_SCHEMA` and
/// `_skill_manage_description`.
///
/// Adapted: "lands in the profile's skills directory or configured
/// skills.create_dir" → "lands in the user's skill library", and "Existing
/// skills are modified wherever they live." is dropped — there is one skill
/// store. The per-action `anyOf` op shapes (Hermes `_op_schema`, with
/// `additionalProperties: false` so a grammar-constrained backend refuses
/// another action's text slot) are verbatim.
const Map<String, dynamic> skillManageToolSchema = {
  'name': 'skill_manage',
  'description':
      'Create, update, or delete skills — your procedural memory for '
      'recurring task types. The call is an operations array (a single edit '
      'is a list of one); it applies atomically — any failure rolls every '
      "touched skill back. Ops: create (full SKILL.md; lands in the user's "
      "skill library; must precede that skill's other ops), patch (targeted "
      'old_string/new_string fix — preferred; content alone REPLACES the '
      'whole file, read it via skill_view() first), write_file/remove_file '
      "(supporting files), delete (sole op only). Keep the description's "
      "first 57 chars a self-contained trigger: 'Use when <trigger>. "
      "<one-line behavior>.' Write lessons, not logs: imperative rule + "
      'why, no PR numbers/dates/incident narration, one rule per lesson, '
      'references/ named by topic (extend before adding). skill_view() shows '
      'format conventions.',
  'parameters': {
    'type': 'object',
    'properties': {
      'operations': {
        'type': 'array',
        'description':
            'Ordered ops; each names its target skill (lowercase, '
            'hyphens/underscores, max 64 chars). Each action is its own '
            "shape; another action's text slot is invalid.",
        'items': {
          'anyOf': [
            {
              'type': 'object',
              'additionalProperties': false,
              'properties': {
                'name': {'type': 'string'},
                'action': {
                  'type': 'string',
                  'enum': ['create'],
                },
                'content': {
                  'type': 'string',
                  'description':
                      'Full SKILL.md text (YAML frontmatter + markdown '
                      'body).',
                },
                'category': {
                  'type': 'string',
                  'description': "Optional category subdir (e.g. 'devops').",
                },
              },
              'required': ['name', 'action', 'content'],
            },
            {
              'type': 'object',
              'additionalProperties': false,
              'properties': {
                'name': {'type': 'string'},
                'action': {
                  'type': 'string',
                  'enum': ['patch'],
                },
                'old_string': {
                  'type': 'string',
                  'description':
                      'Text to find (same matching semantics as the patch '
                      'tool).',
                },
                'new_string': {
                  'type': 'string',
                  'description': 'Replacement; empty string deletes the match.',
                },
                'replace_all': {
                  'type': 'boolean',
                  'description': 'Replace all occurrences (default false).',
                },
                'file_path': {
                  'type': 'string',
                  'description':
                      "Optional supporting file (write_file's shape); "
                      'default SKILL.md.',
                },
              },
              'required': ['name', 'action', 'old_string', 'new_string'],
            },
            {
              'type': 'object',
              'additionalProperties': false,
              'properties': {
                'name': {'type': 'string'},
                'action': {
                  'type': 'string',
                  'enum': ['patch'],
                },
                'content': {
                  'type': 'string',
                  'description':
                      'Full SKILL.md rewrite (REPLACES the whole file; '
                      'last resort).',
                },
              },
              'required': ['name', 'action', 'content'],
            },
            {
              'type': 'object',
              'additionalProperties': false,
              'properties': {
                'name': {'type': 'string'},
                'action': {
                  'type': 'string',
                  'enum': ['write_file'],
                },
                'file_path': {
                  'type': 'string',
                  'description':
                      "Path RELATIVE to the skill's own directory, e.g. "
                      "'references/api.md' — no leading slash, never "
                      'absolute; first segment references/, templates/, '
                      'scripts/, or assets/.',
                },
                'file_content': {
                  'type': 'string',
                  'description': 'Full text of the supporting file.',
                },
              },
              'required': ['name', 'action', 'file_path', 'file_content'],
            },
            {
              'type': 'object',
              'additionalProperties': false,
              'properties': {
                'name': {'type': 'string'},
                'action': {
                  'type': 'string',
                  'enum': ['remove_file'],
                },
                'file_path': {
                  'type': 'string',
                  'description': "Supporting file (write_file's shape).",
                },
              },
              'required': ['name', 'action', 'file_path'],
            },
            {
              'type': 'object',
              'additionalProperties': false,
              'properties': {
                'name': {'type': 'string'},
                'action': {
                  'type': 'string',
                  'enum': ['delete'],
                },
                'absorbed_into': {
                  'type': 'string',
                  'description':
                      'Curator consolidation only: umbrella skill that '
                      'absorbed this one (must exist).',
                },
              },
              'required': ['name', 'action'],
            },
          ],
        },
      },
    },
    'required': ['operations'],
  },
};

/// File tool schemas: read_file, write_file, patch and search_files.
///
/// Ported from Hermes Agent tools/file_tools.py. In Hermes these tools work
/// inside the terminal backend's filesystem. Here they work only on the app
/// workspace — /chat, /project and /home — and never on an SSH computer,
/// which is reached with `terminal`. Every description therefore drops
/// Hermes' "use this instead of cat/grep/sed in terminal" steer (the two
/// tools see different machines) and states the mounts instead.
library;

/// Where the file tools operate; shared by every file schema.
const String workspaceMountsNote =
    'Files live in the app workspace, not on any SSH computer: /chat (this '
    "chat's files, kept across messages), /project (the attached project "
    'folder, when there is one) and /home (files shared by all chats).';

/// Hermes: tools/file_tools.py `READ_FILE_SCHEMA`.
///
/// Adapted: the terminal steer is replaced by [workspaceMountsNote]; the
/// document list names what the workspace extracts (PDF text layer, DOCX,
/// XLSX) instead of Hermes' anydoc list; `path` names the mounts instead of
/// "absolute, relative, or ~/path". Public result descriptions distinguish
/// bounded model-context projections from unchanged raw processor limits.
const Map<String, dynamic> readFileToolSchema = {
  'name': 'read_file',
  'description':
      'Read a text file with line numbers and pagination. Output format: '
      "'LINE_NUM|CONTENT'. Suggests similar filenames if not found. Use "
      'offset and limit for large files. Recognized public results are previews bounded '
      'to 12000 JSON characters and the remaining shared result budget; a '
      'metadata-only result is at most 4096 characters and also fits the '
      'shared budget. Every result, including errors, is capped. Only '
      'complete numbered lines are shown; next_offset is the first omitted '
      'line. public_projection retains native truncation flags and explains '
      'omission. An oversized single line keeps the same next_offset and '
      'requires programmatic processing. If execute_code is available, use '
      'its read_file RPC for exact processing: raw text retains the native '
      '~100K-character limit (truncated_lines flags a partial long line); '
      'raw base64 reads retain the 8 MB byte limit. Public base64 payloads '
      'are always omitted whole, with actual encoding '
      'and byte metadata retained. Documents auto-extract to readable text: '
      'PDF (text layer), Word (.docx) and Excel (.xlsx). Use vision_analyze '
      'for images. $workspaceMountsNote',
  'parameters': {
    'type': 'object',
    'properties': {
      'path': {
        'type': 'string',
        'description':
            'Path to the file to read: /chat/..., /project/... or '
            '/home/... (a relative path resolves under /chat)',
      },
      'offset': {
        'type': 'integer',
        'description':
            'Line number to start reading from (1-indexed, default: 1)',
        'default': 1,
        'minimum': 1,
      },
      'limit': {
        'type': 'integer',
        'description':
            'Maximum number of lines to read (default: 2000, max: 2000). '
            'Public previews are bounded to 12000 JSON characters and the '
            'shared result budget; follow the actual next_offset. Raw '
            'processor text retains the native ~100K-character limit.',
        'default': 2000,
        'maximum': 2000,
      },
      'encoding': {
        'type': 'string',
        'enum': ['base64'],
        'description':
            'Read raw file bytes (native max 8 MB). Public base64 '
            'payloads are omitted whole; if execute_code is available, use '
            'its read_file RPC to process the complete bytes.',
      },
    },
    'required': ['path'],
  },
};

/// Hermes: tools/file_tools.py `WRITE_FILE_SCHEMA`.
///
/// Adapted: the terminal steer is replaced by [workspaceMountsNote]; Hermes'
/// syntax-check and `verified:true` sentences are dropped (the workspace
/// store runs no linters); a sentence says files under /chat appear in the
/// chat, because that is how files are delivered here. The read-before-
/// overwrite guard is kept as a contract for the file-tools adapter.
const Map<String, dynamic> writeFileToolSchema = {
  'name': 'write_file',
  'description':
      'Write text content or base64-encoded bytes to a file, '
      'completely replacing existing content. '
      'Creates parent directories automatically. OVERWRITES the entire file '
      "— use 'patch' for targeted edits. For an EXISTING file, call "
      'read_file first: write_file refuses (file untouched) when this task '
      'has no complete current consumer read or its own write of the file, '
      'or the file changed since. Omitted public lines/bytes do not count; '
      'on refusal, read every continuation (or process a full raw read), '
      'merge, then retry. Files written under /chat '
      'appear in the chat as file cards the user can open. '
      '$workspaceMountsNote',
  'parameters': {
    'type': 'object',
    'properties': {
      'path': {
        'type': 'string',
        'description':
            'Path to the file to write (will be created if it doesn\'t '
            'exist, overwritten if it does): /chat/..., /project/... or '
            '/home/...',
      },
      'content': {
        'type': 'string',
        'description': 'Complete content to write to the file',
      },
      'content_base64': {
        'type': 'string',
        'description': 'Raw file bytes encoded as base64 (max 8 MB).',
      },
    },
    'required': ['path'],
  },
};

/// Hermes: tools/file_tools.py `PATCH_SCHEMA` (the replace-only base shape).
///
/// Adapted: the terminal steer, "(9 strategies)" and the syntax-check
/// sentence are dropped — the workspace uses the skill store's exact-then-
/// whitespace-tolerant matcher and runs no linters. Hermes' V4A multi-file
/// patch mode, which it layers on only for OpenAI-family models, is not
/// advertised.
const Map<String, dynamic> patchToolSchema = {
  'name': 'patch',
  'description':
      'Targeted find-and-replace edits in files. Uses fuzzy matching so '
      "minor whitespace/indentation differences won't break it. Returns a "
      'unified diff. Finds a unique string and replaces it. '
      '$workspaceMountsNote',
  'parameters': {
    'type': 'object',
    'properties': {
      'path': {'type': 'string', 'description': 'File path to edit.'},
      'old_string': {
        'type': 'string',
        'description':
            'Exact text to find and replace. Must be unique in the file '
            'unless replace_all=true. Include surrounding context lines to '
            'ensure uniqueness.',
      },
      'new_string': {
        'type': 'string',
        'description':
            'Changed replacement text; it must differ from old_string. Pass '
            "empty string '' to delete the matched text.",
      },
      'replace_all': {
        'type': 'boolean',
        'description':
            'Replace all occurrences instead of requiring a unique match '
            '(default: false)',
        'default': false,
      },
    },
    'required': ['path', 'old_string', 'new_string'],
  },
};

/// Hermes: tools/file_tools.py `SEARCH_FILES_SCHEMA`.
///
/// Adapted: the terminal steer, "Ripgrep-backed" and the macOS TCC note are
/// dropped (the workspace is the app's own store); "Also use this instead
/// of ls" → "Also use this to list files"; `path` defaults to /chat instead
/// of the working directory; the glob examples use Markdown/CSV instead of
/// Python files.
const Map<String, dynamic> searchFilesToolSchema = {
  'name': 'search_files',
  'description':
      'Search file contents or find files by name. $workspaceMountsNote\n'
      '\n'
      "Content search (target='content'): Regex search inside files. "
      'Output modes: full matches with line numbers, file paths only, or '
      'match counts.\n'
      '\n'
      "File search (target='files'): Find files by glob pattern (e.g., "
      "'*.md', '*report*'). Also use this to list files. Discovery order is "
      'the fast bounded default; exact global newest-first order is an '
      'explicit opt-in and may scan the full tree.',
  'parameters': {
    'type': 'object',
    'properties': {
      'pattern': {
        'type': 'string',
        'description':
            'Regex pattern for content search, or glob pattern (e.g., '
            "'*.csv') for file search",
      },
      'target': {
        'type': 'string',
        'enum': ['content', 'files'],
        'description':
            "'content' searches inside file contents, 'files' searches for "
            'files by name',
        'default': 'content',
      },
      'path': {
        'type': 'string',
        'description':
            'Directory or file to search in: /chat, /project or /home, or a '
            'path below one (default: /chat)',
        'default': '/chat',
      },
      'file_glob': {
        'type': 'string',
        'description':
            "Filter files by pattern in grep mode (e.g., '*.md' to only "
            'search Markdown files)',
      },
      'limit': {
        'type': 'integer',
        'description': 'Maximum number of results to return (default: 50)',
        'default': 50,
      },
      'offset': {
        'type': 'integer',
        'description': 'Skip first N results for pagination (default: 0)',
        'default': 0,
      },
      'order': {
        'type': 'string',
        'enum': ['discovery', 'modified'],
        'description':
            "File-search order: 'discovery' is fast bounded traversal order; "
            "'modified' is exact global newest-first and may scan the full "
            'tree; ignored for content',
        'default': 'discovery',
      },
      'output_mode': {
        'type': 'string',
        'enum': ['content', 'files_only', 'count'],
        'description':
            "Output format for grep mode: 'content' shows matching lines with "
            "line numbers, 'files_only' lists file paths, 'count' shows match "
            'counts per file',
        'default': 'content',
      },
      'context': {
        'type': 'integer',
        'description':
            'Number of context lines before and after each match (grep mode '
            'only)',
        'default': 0,
      },
    },
    'required': ['pattern'],
  },
};

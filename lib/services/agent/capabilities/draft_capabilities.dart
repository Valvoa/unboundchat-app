// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

/// Creates a local editable email-draft artifact without contacting a provider.
class AgentCreateEmailDraftCapability extends WorkspaceCapability {
  const AgentCreateEmailDraftCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_create_email_draft',
    description:
        'Create a local editable email draft artifact in the agent workspace. '
        'This stores recipients, subject, body, reply thread handle, account '
        'alias, status, and attachment metadata only inside the user-visible '
        'artifact JSON. It does not create provider drafts, send email, call '
        'Gmail APIs, upload attachments, or mutate any external system.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'properties': {
        'to': {
          'type': 'array',
          'items': {'type': 'string'},
          'maxItems': 100,
        },
        'cc': {
          'type': 'array',
          'items': {'type': 'string'},
          'maxItems': 100,
        },
        'bcc': {
          'type': 'array',
          'items': {'type': 'string'},
          'maxItems': 100,
        },
        'subject': {'type': 'string', 'maxLength': 998},
        'body': {'type': 'string', 'maxLength': maxArtifactContentChars},
        'reply_thread_id': {
          'type': 'string',
          'description':
              'Optional local Gmail thread_item_uuid handle. Do not pass raw '
              'provider message or thread IDs.',
        },
        'source_event_id': {
          'type': 'string',
          'description':
              'Optional local Calendar event item UUID handle for source '
              'reference. Do not pass raw provider event IDs.',
        },
        'source_thread_id': {
          'type': 'string',
          'description':
              'Optional local Gmail thread_item_uuid handle for source '
              'reference. Do not pass raw provider message or thread IDs.',
        },
        'provider_account_alias': {
          'type': 'string',
          'description':
              'Optional local account alias for the user to review. Do not '
              'include OAuth tokens, account IDs, or secrets.',
        },
        'attachments': {
          'type': 'array',
          'maxItems': 25,
          'items': {
            'type': 'object',
            'properties': {
              'file_name': {'type': 'string'},
              'mime_type': {'type': 'string'},
              'size_bytes': {'type': 'integer', 'minimum': 0},
            },
          },
        },
        'status': {
          'type': 'string',
          'enum': ['editing', 'ready', 'archived'],
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final rawDraft = AgentEmailDraft.fromArguments(call.arguments);
    final validation = rawDraft.validate();
    if (!validation.isValid) {
      return AgentCapabilityResult.failure(
        'Email draft validation failed: '
        '${validation.issues.map((issue) => issue.name).join(",")}.',
      );
    }
    final draft = rawDraft.normalizedForSave();
    final file = await workspaceRepository.createArtifact(
      run: call.run,
      fileName: 'email_draft.json',
      content: draft.toJsonString(),
      mimeType: agentEmailDraftMimeType,
      metadata: {...draft.safeMetadata(), 'generatedBy': 'agent_capability'},
    );
    call.throwIfCancelled();
    return AgentCapabilityResult.ok(
      draft.safeResultFields(
        fileId: file.syncId ?? file.id.toString(),
        fileName: file.fileName,
        sizeBytes: file.fileSize,
      ),
    );
  }
}

/// Creates a local calendar-event draft artifact without inviting attendees.
class AgentCreateCalendarEventDraftCapability extends WorkspaceCapability {
  const AgentCreateCalendarEventDraftCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_create_calendar_event_draft',
    description:
        'Create a local editable Calendar event draft artifact in the agent '
        'workspace. This stores title, timezone-aware start and end values, '
        'location, conferencing note, attendees, description, calendar target '
        'alias, source handles, and status only inside the user-visible '
        'artifact JSON. It does not create provider calendar events, call '
        'Calendar APIs, invite attendees, or mutate any external system.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'properties': {
        'title': {'type': 'string', 'maxLength': 512},
        'start_time': {
          'type': 'string',
          'description':
              'ISO-8601 local or offset datetime. Include timezone or pass '
              'timezone separately before marking ready.',
        },
        'end_time': {
          'type': 'string',
          'description':
              'ISO-8601 local or offset datetime. Must be after start_time '
              'before marking ready.',
        },
        'timezone': {
          'type': 'string',
          'description':
              'Optional IANA timezone such as Europe/Warsaw, UTC, or a fixed '
              'offset such as +02:00.',
        },
        'location': {'type': 'string', 'maxLength': 512},
        'conferencing_note': {'type': 'string', 'maxLength': 1000},
        'attendees': {
          'type': 'array',
          'items': {'type': 'string'},
          'maxItems': 100,
        },
        'description': {'type': 'string', 'maxLength': maxArtifactContentChars},
        'calendar_target_alias': {
          'type': 'string',
          'description':
              'Optional local Calendar alias such as cal_0123456789abcdef. '
              'Do not pass raw provider calendar IDs.',
        },
        'source_thread_id': {
          'type': 'string',
          'description':
              'Optional local Gmail thread item UUID handle. Do not pass raw '
              'provider message or thread IDs.',
        },
        'source_event_id': {
          'type': 'string',
          'description':
              'Optional local Calendar event item UUID handle. Do not pass raw '
              'provider event IDs.',
        },
        'status': {
          'type': 'string',
          'enum': ['editing', 'ready', 'archived'],
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final rawDraft = AgentCalendarEventDraft.fromArguments(call.arguments);
    final validation = rawDraft.validate();
    if (!validation.isValid) {
      return AgentCapabilityResult.failure(
        'Calendar event draft validation failed: '
        '${validation.issues.map((issue) => issue.name).join(",")}.',
      );
    }
    final draft = rawDraft.normalizedForSave();
    final file = await workspaceRepository.createArtifact(
      run: call.run,
      fileName: 'calendar_event_draft.json',
      content: draft.toJsonString(),
      mimeType: agentCalendarEventDraftMimeType,
      metadata: {...draft.safeMetadata(), 'generatedBy': 'agent_capability'},
    );
    call.throwIfCancelled();
    return AgentCapabilityResult.ok(
      draft.safeResultFields(
        fileId: file.syncId ?? file.id.toString(),
        fileName: file.fileName,
        sizeBytes: file.fileSize,
      ),
    );
  }
}

/// Writes a reviewable agenda artifact from bounded derived connector context.
class AgentCreateAgendaSummaryCapability extends WorkspaceCapability {
  const AgentCreateAgendaSummaryCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_create_agenda_summary',
    description:
        'Create a local user-reviewable agenda or meeting preparation summary '
        'artifact from selected Calendar metadata and optional Gmail thread '
        'context. Pass only derived summaries, counts, and local source '
        'handles. Do not pass raw event descriptions, raw mail bodies, '
        'provider IDs, attendee identity dumps, OAuth tokens, or secrets. '
        'This does not send email, create provider drafts, invite attendees, '
        'call Calendar or Gmail write APIs, or mutate any external system.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    requiredPermissionCategories: [
      AgentPermissionCategory.connectorMetadataRead,
      AgentPermissionCategory.workspaceArtifactWrite,
    ],
    parameters: {
      'type': 'object',
      'properties': {
        'title': {'type': 'string', 'maxLength': 240},
        'overview': {'type': 'string', 'maxLength': 6000},
        'range_start': {
          'type': 'string',
          'description':
              'Optional ISO-8601 start of the summarized agenda window.',
        },
        'range_end': {
          'type': 'string',
          'description':
              'Optional ISO-8601 end of the summarized agenda window.',
        },
        'events': _agendaSummaryItemsSchema,
        'agenda_items': _agendaSummaryItemsSchema,
        'decisions': _agendaSummaryItemsSchema,
        'follow_ups': _agendaSummaryItemsSchema,
        'source_event_ids': {
          'type': 'array',
          'maxItems': 100,
          'items': {
            'type': 'string',
            'description':
                'Local Calendar event item UUID handles only. Do not pass raw '
                'provider event IDs.',
          },
        },
        'source_thread_ids': {
          'type': 'array',
          'maxItems': 100,
          'items': {
            'type': 'string',
            'description':
                'Local Gmail thread item UUID handles only. Do not pass raw '
                'provider message or thread IDs.',
          },
        },
        'status': {
          'type': 'string',
          'enum': ['review', 'accepted', 'archived'],
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final rawSummary = AgentAgendaSummary.fromArguments(call.arguments);
    final validation = rawSummary.validate();
    if (!validation.isValid) {
      return AgentCapabilityResult.failure(
        'Agenda summary validation failed: '
        '${validation.issues.map((issue) => issue.name).join(",")}.',
      );
    }
    final summary = rawSummary.normalizedForSave();
    final file = await workspaceRepository.createArtifact(
      run: call.run,
      fileName: 'agenda_summary.json',
      content: summary.toJsonString(),
      mimeType: agentAgendaSummaryMimeType,
      metadata: {...summary.safeMetadata(), 'generatedBy': 'agent_capability'},
    );
    call.throwIfCancelled();
    return AgentCapabilityResult.ok(
      summary.safeResultFields(
        fileId: file.syncId ?? file.id.toString(),
        fileName: file.fileName,
        sizeBytes: file.fileSize,
      ),
    );
  }
}

/// Writes local follow-up suggestions without creating tasks, drafts, or memory.
class AgentCreateEmailFollowUpSuggestionsCapability
    extends WorkspaceCapability {
  const AgentCreateEmailFollowUpSuggestionsCapability(
    super.workspaceRepository,
  );

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_create_email_follow_up_suggestions',
    description:
        'Create a local user-reviewable artifact containing follow-up '
        'suggestions extracted from active in-memory Gmail thread context. '
        'Pass only extracted tasks, decisions, agenda items, reply draft '
        'ideas, and local source handles. Do not pass raw thread bodies, '
        'message bodies, provider IDs, or secrets. This does not create '
        'tasks, save long-term memory, create email drafts, call Gmail APIs, '
        'or mutate any external system.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'properties': {
        'source_thread_id': {
          'type': 'string',
          'description':
              'Optional local Gmail thread item UUID handle. Do not pass raw '
              'provider message or thread IDs.',
        },
        'source_account_alias': {
          'type': 'string',
          'description':
              'Optional local account alias for review. Do not include '
              'OAuth tokens, account IDs, or secrets.',
        },
        'source_message_count': {'type': 'integer', 'minimum': 0},
        'tasks': _emailFollowUpItemsSchema,
        'decisions': _emailFollowUpItemsSchema,
        'agenda_items': _emailFollowUpItemsSchema,
        'reply_draft_ideas': _emailFollowUpItemsSchema,
        'status': {
          'type': 'string',
          'enum': ['review', 'accepted', 'archived'],
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final rawSuggestions = AgentEmailFollowUpSuggestions.fromArguments(
      call.arguments,
    );
    final validation = rawSuggestions.validate();
    if (!validation.isValid) {
      return AgentCapabilityResult.failure(
        'Email follow-up suggestion validation failed: '
        '${validation.issues.map((issue) => issue.name).join(",")}.',
      );
    }
    final suggestions = rawSuggestions.normalizedForSave();
    final file = await workspaceRepository.createArtifact(
      run: call.run,
      fileName: 'gmail_follow_ups.json',
      content: suggestions.toJsonString(),
      mimeType: agentEmailFollowUpSuggestionsMimeType,
      metadata: {
        ...suggestions.safeMetadata(),
        'generatedBy': 'agent_capability',
      },
    );
    call.throwIfCancelled();
    return AgentCapabilityResult.ok(
      suggestions.safeResultFields(
        fileId: file.syncId ?? file.id.toString(),
        fileName: file.fileName,
        sizeBytes: file.fileSize,
      ),
    );
  }
}

const _agendaSummaryItemsSchema = {
  'type': 'array',
  'maxItems': 40,
  'items': {
    'type': 'object',
    'required': ['title'],
    'properties': {
      'title': {'type': 'string', 'maxLength': 240},
      'summary': {'type': 'string', 'maxLength': 2000},
      'start_time': {
        'type': 'string',
        'description': 'Optional ISO-8601 local or offset datetime.',
      },
      'end_time': {
        'type': 'string',
        'description': 'Optional ISO-8601 local or offset datetime.',
      },
      'location': {'type': 'string', 'maxLength': 240},
      'attendee_count': {'type': 'integer', 'minimum': 0},
      'source_event_id': {
        'type': 'string',
        'description':
            'Optional local Calendar event item UUID handle. Do not pass raw '
            'provider event IDs.',
      },
      'source_thread_id': {
        'type': 'string',
        'description':
            'Optional local Gmail thread item UUID handle. Do not pass raw '
            'provider message or thread IDs.',
      },
    },
  },
};

const _emailFollowUpItemsSchema = {
  'type': 'array',
  'maxItems': 25,
  'items': {
    'type': 'object',
    'required': ['title'],
    'properties': {
      'title': {'type': 'string', 'maxLength': 240},
      'details': {'type': 'string', 'maxLength': 2000},
      'owner_hint': {'type': 'string', 'maxLength': 160},
      'due_hint': {'type': 'string', 'maxLength': 160},
      'confidence': {'type': 'number', 'minimum': 0, 'maximum': 1},
    },
  },
};

// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../../core/database/conversation_preferences_store.dart';
import '../../../core/errors/exceptions.dart';
import '../../../services/e2e/agent_profile.dart';
import '../../../services/hermes/hermes_history_import_wire.dart';
import '../../../services/icon_classifier/hermes_title_icons.dart';
import '../../../services/logging/log_event.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../chat/domain/conversation_unread.dart';
import '../hermes_messenger.dart';
import '../hermes_recovery.dart';
import '../verified_engine_snapshot.dart';
import 'hermes_media_store.dart';
import 'hermes_store_context.dart';
import 'src/hermes_e2e_store_hooks.dart';
import 'src/hermes_media_store_hooks.dart' show HermesMediaOutboxRecord;

/// Owns authenticated engine evidence, history imports and encrypted text lookup.
final class HermesE2eStore {
  HermesE2eStore(this._context, this._mediaStore, this._hooks);

  final HermesStoreContext _context;
  final HermesMediaStore _mediaStore;
  final HermesE2eStoreHooks _hooks;
  final _verifiedEngines = <String, VerifiedEngineSnapshot>{};
  AppDatabase get _db => _context.db;
  HermesAccountAuthority get _accountAuthority => _context.accountAuthority;
  DateTime Function() get _now => _context.now;
  HermesTitleIcons get _titleIcons => _context.titleIcons;
  Future<HermesGatewayDeliverySnapshot?> Function(String)
  get loadGatewayDeliverySnapshot => _hooks.loadGatewayDeliverySnapshot;
  Future<HermesGatewayRecoverySnapshot?> Function(String)
  get loadGatewayRecovery => _hooks.loadGatewayRecovery;
  Future<HermesGatewayRecoverySnapshot> Function(HermesRecipientAdoption)
  get adoptRecipient => _hooks.adoptRecipient;
  Future<HermesMediaOutboxRecord> Function(int) get _outboxForLocalMessage =>
      _hooks.outboxForLocalMessage;
  void Function(LogEvent, {required Map<String, LogValue> fields})?
  get historyDiagnostics => _hooks.historyDiagnostics();

  Future<String> e2eTextRequestId(String clientMessageId) async {
    final mutation =
        await (_db.select(_db.hermesConversationMutations)
              ..where((t) => t.clientActionId.equals(clientMessageId)))
            .getSingleOrNull();
    return mutation == null
        ? clientMessageId.replaceAll('-', '')
        : const Uuid()
              .v5(
                Namespace.url.value,
                'unboundchat:e2e:actions:$clientMessageId',
              )
              .replaceAll('-', '');
  }

  /// Reads the original text identity and current fence without claiming work.
  /// A restarted reader must never infer a durable send from a reply alone.
  Future<({HermesOutboxAttemptFence attempt, bool attempting})?>
  loadE2eTextOutboxReply(String gatewayId, String requestId) async {
    if (_accountAuthority.terminal) return null;
    final snapshot = await loadGatewayDeliverySnapshot(gatewayId);
    if (snapshot == null) return null;
    final matches = <HermesPendingOutboxItem>[];
    for (final item in snapshot.pendingItems) {
      if (await e2eTextRequestId(item.clientMessageId) == requestId) {
        matches.add(item);
      }
    }
    if (matches.length != 1) return null;
    final record = await _outboxForLocalMessage(matches.single.localMessageId);
    final item = record.item;
    final binding = record.binding;
    final channel = record.channel;
    final gateway = record.gateway;
    final message = record.message;
    // Quarantine forbids replay, not settlement of an authenticated acceptance
    // bound to this attempted request. Returning its fence does not claim work.
    if (item.firstAttemptAt == null ||
        item.state != HermesOutboxState.attempting &&
            item.state != HermesOutboxState.backoff &&
            item.state != HermesOutboxState.needsReview ||
        gateway.availability != HermesGatewayAvailability.available ||
        gateway.recoveryState != HermesRecoveryState.normal ||
        gateway.restoredAwaitingRecipient ||
        channel.availability != HermesChannelAvailability.available ||
        record.conversation.isDeleted ||
        message.isDeleted ||
        await _mediaStore.mediaForBinding(binding.id) != null) {
      return null;
    }
    return (
      attempting: item.state == HermesOutboxState.attempting,
      attempt: HermesOutboxAttemptFence(
        outboxId: item.id,
        attemptFence: item.attemptFence,
        gatewayId: gateway.gatewayId,
        channelId: channel.channelId,
        rootChannelId: channel.rootChannelId,
        localMessageId: message.id,
        clientMessageId: binding.clientMessageId!,
        text: message.content,
        retryCount: item.retryCount,
        firstAttemptAt: item.firstAttemptAt!,
        replyToRelayMessageId: record.richState?.replyToRelayMessageId,
      ),
    );
  }

  Future<void> adoptE2eScope(
    String gatewayId,
    String deviceId,
    String generation,
  ) async {
    final stored = await loadGatewayRecovery(gatewayId);
    await adoptRecipient(
      HermesRecipientAdoption(
        gatewayId: gatewayId,
        registeredRecipientId: deviceId,
        registeredDeviceGeneration: generation,
        protocol: HermesRecipientProtocol.version2,
        expectedStoredEpoch: stored == null
            ? null
            : HermesStoredRecipientEpoch(
                recipientId: stored.recipientId,
                deviceGeneration: stored.deviceGeneration,
              ),
      ),
    );
    // Adoption already checks the exact stored epoch and handles restore. A
    // repeated authenticated scope must not churn gateway/list subscriptions.
    final current = await (_db.select(
      _db.hermesGatewayAccounts,
    )..where((t) => t.gatewayId.equals(gatewayId))).getSingle();
    if (current.availability == HermesGatewayAvailability.available) return;
    await (_db.update(
      _db.hermesGatewayAccounts,
    )..where((t) => t.gatewayId.equals(gatewayId))).write(
      HermesGatewayAccountsCompanion(
        availability: const Value(HermesGatewayAvailability.available),
        updatedAt: Value(_now()),
      ),
    );
  }

  /// Separates the account relay's topology from device-key mailbox gateways.
  void setE2eGateways(Set<String> ids) {
    final retired = _context.e2eGateways.replace(ids);
    // Route discovery cannot invalidate verification for unrelated Simple agents.
    _verifiedEngines.removeWhere((id, _) => retired.contains(id));
  }

  /// Call only with the binding's authenticated profile. JSON settings survive
  /// binding retirement; routing and full profiles deliberately do not.
  /// Snapshot storage is best effort: failures are diagnosed here and never
  /// escape to profile consumers. Owner/generation checks belong to callers.
  Future<void> recordVerifiedAgentProfile(
    String gatewayId,
    AgentProfile profile,
  ) async {
    final watch = Stopwatch()..start();
    final snapshot = VerifiedEngineSnapshot(profile.engine, _now().toUtc());
    // Verification remains useful for new chats even if backfill cannot commit.
    _verifiedEngines[gatewayId] = snapshot;
    _recordEngineSnapshot(
      'started',
      engine: profile.engine,
      gatewayId: gatewayId,
    );
    var skipped = 0;
    Object? invalidSettings;
    late final int count;
    try {
      count = await _db.transaction(() async {
        final rows = await (_db.select(_db.conversations).join([
          innerJoin(
            _db.hermesChannelBindings,
            _db.hermesChannelBindings.conversationId.equalsExp(
              _db.conversations.id,
            ),
          ),
          innerJoin(
            _db.hermesGatewayAccounts,
            _db.hermesGatewayAccounts.id.equalsExp(
              _db.hermesChannelBindings.gatewayAccountId,
            ),
          ),
        ])..where(_db.hermesGatewayAccounts.gatewayId.equals(gatewayId))).get();
        var written = 0;
        for (final row in rows) {
          final conversation = row.readTable(_db.conversations);
          if (conversation.isDeleted) continue;
          late final Map<String, dynamic> settings;
          try {
            final decoded = conversation.agentSettings == null
                ? <String, dynamic>{}
                : jsonDecode(conversation.agentSettings!);
            if (decoded is! Map<String, dynamic>) {
              throw const FormatException('settings_shape');
            }
            settings = decoded;
            if (VerifiedEngineSnapshot.parse(
                  conversation.agentSettings,
                )?.engineKind ==
                profile.engine) {
              continue;
            }
            // A rollback reports snapshot_store_failed instead of skipped rows.
            // log-hygiene: ignore _recordEngineSnapshot aggregates after commit.
          } on Object catch (error) {
            skipped++;
            invalidSettings ??= error;
            continue;
          }
          settings[VerifiedEngineSnapshot.settingsKey] = snapshot.toJson();
          await (_db.update(
            _db.conversations,
          )..where((t) => t.id.equals(conversation.id))).write(
            ConversationsCompanion(agentSettings: Value(jsonEncode(settings))),
          );
          written++;
        }
        return written;
      });
      // log-hygiene: ignore _recordEngineSnapshot reports via the injected sink.
    } on Object catch (error) {
      _recordEngineSnapshot(
        'snapshot_store_failed',
        error: error,
        gatewayId: gatewayId,
        elapsed: watch.elapsed,
      );
      return;
    }
    if (skipped > 0) {
      _recordEngineSnapshot(
        'invalid_snapshot',
        error: invalidSettings,
        count: skipped,
        gatewayId: gatewayId,
        elapsed: watch.elapsed,
      );
    }
    _recordEngineSnapshot(
      count == 0 ? 'verified_profile_observed' : 'backfilled',
      engine: profile.engine,
      count: count,
      gatewayId: gatewayId,
      elapsed: watch.elapsed,
    );
  }

  void _recordEngineSnapshot(
    String reason, {
    AgentEngineKind? engine,
    Object? error,
    int count = 0,
    String? gatewayId,
    Duration? elapsed,
  }) {
    final sink = historyDiagnostics;
    if (sink == null) throw StateError('snapshot_diagnostics_required');
    engineSnapshotDiagnostic(
      reason,
      emit: sink,
      engine: engine,
      error: error,
      count: count,
      gatewayId: gatewayId,
      elapsed: elapsed,
    );
  }

  Value<String?> engineSnapshotSettings(String gatewayId) {
    final snapshot = _verifiedEngines[gatewayId];
    if (snapshot == null) {
      return const Value.absent();
    }
    _recordEngineSnapshot(
      'recorded',
      engine: snapshot.engineKind,
      count: 1,
      gatewayId: gatewayId,
    );
    return Value(
      jsonEncode({VerifiedEngineSnapshot.settingsKey: snapshot.toJson()}),
    );
  }

  void recordHistory(
    LogEvent event, {
    Map<String, LogValue> fields = const {},
  }) {
    final sink = historyDiagnostics;
    if (sink == null) {
      throw StateError('history_diagnostics_required');
    }
    sink(event, fields: fields);
  }

  /// Apply only a connector-authenticated history_import_v1 result.
  Future<int> applyHistoryImport(
    String gatewayId,
    Map<String, dynamic> result, {
    String? run,
    int? runTotal,
  }) async {
    final watch = Stopwatch()..start();
    recordHistory(
      LogEvents.apiHistoryImportStarted,
      fields: {'readOnly': LogValue.flag(true)},
    );
    try {
      validateHistoryImportResult(result);
      if (result['command'] == 'list') {
        throw ArgumentError('history_result');
      }
      String? committedState;
      AgentEngineKind? recordedEngine;
      final id = await _db.transaction(() async {
        final gateway = await (_db.select(
          _db.hermesGatewayAccounts,
        )..where((t) => t.gatewayId.equals(gatewayId))).getSingle();
        final s = result['session'] as Map<String, dynamic>;
        final remote = s['conversation'] as String;
        final existing =
            await (_db.select(_db.hermesChannelBindings)..where(
                  (t) =>
                      t.gatewayAccountId.equals(gateway.id) &
                      t.channelId.equals(remote),
                ))
                .getSingleOrNull();
        final previous = existing == null
            ? null
            : await (_db.select(_db.conversations)
                    ..where((t) => t.id.equals(existing.conversationId)))
                  .getSingle();
        if (previous?.isDeleted == true) {
          throw StateError('history_deleted');
        }
        final settings = previous?.agentSettings == null
            ? <String, dynamic>{}
            : jsonDecode(previous!.agentSettings!) as Map<String, dynamic>;
        final snapshot = _verifiedEngines[gatewayId];
        if (snapshot != null &&
            !settings.containsKey(VerifiedEngineSnapshot.settingsKey)) {
          settings[VerifiedEngineSnapshot.settingsKey] = snapshot.toJson();
          recordedEngine = snapshot.engineKind;
        }
        final old = settings['historyImport'] as Map<String, dynamic>?;
        if (existing != null &&
            (old == null || old['importedFrom'] != s['importedFrom'])) {
          throw StateError('history_identity_conflict');
        }
        final page = result['command'] == 'page';
        final sameJob = old?['job'] == result['job'];
        if (old == null && result['command'] != 'begin' && !page) {
          throw StateError('history_checkpoint_missing');
        }
        if (old != null && !sameJob && result['command'] != 'begin') {
          throw StateError('history_job_conflict');
        }
        final expected = sameJob ? old!['cursor'] : {'after': 0, 'offset': 0};
        final pageHash = page ? historyImportFingerprint(result) : null;
        final replay =
            page &&
            sameJob &&
            old?['lastPageHash'] != null &&
            _historyCursorEqual(old?['cursor'], result['next']);
        if (page &&
            !replay &&
            !_historyCursorEqual(expected, result['cursor'])) {
          throw StateError('history_cursor_conflict');
        }
        if (replay && old?['lastPageHash'] != pageHash) {
          throw StateError('history_page_conflict');
        }
        final started = DateTime.fromMillisecondsSinceEpoch(
          s['startedAt'] as int,
        );
        final conversationId =
            existing?.conversationId ??
            await _db
                .into(_db.conversations)
                .insert(
                  ConversationsCompanion.insert(
                    title: s['title'] as String? ?? '',
                    kind: const Value(ConversationKind.hermesRelay),
                    createdAt: Value(started),
                    updatedAt: Value(
                      DateTime.fromMillisecondsSinceEpoch(
                        (s['endedAt'] ?? s['startedAt']) as int,
                      ),
                    ),
                  ),
                );
        final channelId =
            existing?.id ??
            await _db
                .into(_db.hermesChannelBindings)
                .insert(
                  HermesChannelBindingsCompanion.insert(
                    gatewayAccountId: gateway.id,
                    conversationId: conversationId,
                    channelId: remote,
                    displayName: s['title'] as String? ?? '',
                    origin: const Value('history_import'),
                    // No live route: even a restored database cannot turn this into a send.
                    routeKind: const Value(
                      HermesConversationRouteKind.legacyUnresolved,
                    ),
                    availability: const Value(
                      HermesChannelAvailability.archived,
                    ),
                  ),
                );
        if (page && !replay) {
          for (final raw in result['events'] as List) {
            await _importHistoricalMessage(
              channelId,
              conversationId,
              raw as Map<String, dynamic>,
            );
          }
        }
        // A control receipt reports connector progress. Only a committed page
        // can prove this device has received all historical text.
        committedState = sameJob && old?['state'] == 'complete'
            ? 'complete'
            : !page && result['state'] == 'complete'
            ? 'active'
            : result['state'] as String;
        settings['historyImport'] = {
          'importedFrom': s['importedFrom'],
          'readOnly': true,
          if (run != null)
            'run': run
          else if (sameJob && old?['run'] != null)
            'run': old!['run'],
          if (runTotal != null)
            'runTotal': runTotal
          else if (sameJob && old?['runTotal'] != null)
            'runTotal': old!['runTotal'],
          'job': result['job'],
          'session': s['session'],
          'state': committedState,
          'lastPageHash': page
              ? pageHash
              : sameJob
              ? old!['lastPageHash']
              : null,
          'cursor': page
              ? result['next']
              : sameJob
              ? old!['cursor']
              : result['cursor'],
        };
        await (_db.update(
          _db.conversations,
        )..where((t) => t.id.equals(conversationId))).write(
          ConversationsCompanion(agentSettings: Value(jsonEncode(settings))),
        );
        await ConversationPreferencesStore(_db).apply(conversationId);
        return conversationId;
      });
      if (recordedEngine != null) {
        _recordEngineSnapshot(
          'recorded',
          engine: recordedEngine,
          gatewayId: gatewayId,
          count: 1,
          elapsed: watch.elapsed,
        );
      }
      recordHistory(
        result['state'] == 'cancelled'
            ? LogEvents.apiHistoryImportCancelled
            : LogEvents.apiHistoryImportOk,
        fields: {
          'operation': LogValue.name(historyImportOperation(result)),
          'state': LogValue.token(committedState!),
          'count': LogValue.count((result['events'] as List? ?? []).length),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return id;
    } catch (error) {
      recordHistory(
        LogEvents.apiHistoryImportFailed,
        fields: {
          'reason': LogValue.name(historyImportFault(error)),
          'errorRuntimeType': LogValue.errorType(error),
          'operation': LogValue.name(historyImportOperation(result)),
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentSessionPersistFailed,
          ),
        },
      );
      rethrow;
    }
  }

  /// The checkpoint is stored in the same transaction as the historical text.
  Future<Map<String, dynamic>?> historyImportCheckpoint(
    int conversationId,
  ) async {
    try {
      final c = await (_db.select(
        _db.conversations,
      )..where((t) => t.id.equals(conversationId))).getSingle();
      if (c.kind != ConversationKind.hermesRelay || c.agentSettings == null) {
        return null;
      }
      return (jsonDecode(c.agentSettings!)
              as Map<String, dynamic>)['historyImport']
          as Map<String, dynamic>?;
    } catch (error) {
      recordHistory(
        LogEvents.apiHistoryImportFailed,
        fields: {
          'reason': LogValue.name(historyImportFault(error)),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      rethrow;
    }
  }

  /// Local-only recovery inventory, scoped to one gateway and partition.
  Future<List<Map<String, dynamic>>> historyImportCheckpoints(
    String gatewayId,
  ) async {
    try {
      final query =
          _db.select(_db.conversations).join([
            innerJoin(
              _db.hermesChannelBindings,
              _db.hermesChannelBindings.conversationId.equalsExp(
                _db.conversations.id,
              ),
            ),
            innerJoin(
              _db.hermesGatewayAccounts,
              _db.hermesGatewayAccounts.id.equalsExp(
                _db.hermesChannelBindings.gatewayAccountId,
              ),
            ),
          ])..where(
            _db.hermesGatewayAccounts.gatewayId.equals(gatewayId) &
                _db.hermesChannelBindings.origin.equals('history_import') &
                _db.conversations.isDeleted.equals(false),
          );
      final rows = await query.get();
      final checkpoints = <Map<String, dynamic>>[];
      var skipped = 0;
      Object? invalidSettings;
      for (final row in rows) {
        final conversation = row.readTable(_db.conversations);
        if (conversation.agentSettings == null) continue;
        try {
          final settings = jsonDecode(conversation.agentSettings!);
          if (settings is! Map<String, dynamic>) {
            throw const FormatException('settings_shape');
          }
          final checkpoint = settings['historyImport'];
          if (checkpoint == null) continue;
          if (checkpoint is! Map<String, dynamic>) {
            throw const FormatException('checkpoint_shape');
          }
          checkpoints.add({...checkpoint, 'conversationId': conversation.id});
          // log-hygiene: ignore recordHistory aggregates skipped rows below.
        } on FormatException catch (error) {
          skipped++;
          invalidSettings ??= error;
        }
      }
      if (skipped > 0) {
        recordHistory(
          LogEvents.apiHistoryImportDegraded,
          fields: {
            'operation': LogValue.token('checkpoints'),
            'count': LogValue.count(skipped),
            'errorRuntimeType': LogValue.errorType(invalidSettings),
            'errorCode': LogValue.errorCode(
              AppErrorCode.hermesHistorySettingsInvalid,
            ),
          },
        );
      }
      return checkpoints;
    } catch (error) {
      recordHistory(
        LogEvents.apiHistoryImportFailed,
        fields: {
          'operation': LogValue.token('checkpoints'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      rethrow;
    }
  }

  Future<void> _importHistoricalMessage(
    int channelId,
    int conversationId,
    Map<String, dynamic> e,
  ) async {
    final key = 'hi-${e['message']}';
    final binding =
        await (_db.select(_db.hermesMessageBindings)..where(
              (t) =>
                  t.channelBindingId.equals(channelId) &
                  t.relayMessageId.equals(key),
            ))
            .getSingleOrNull();
    final previous = binding == null
        ? null
        : await (_db.select(
            _db.messages,
          )..where((t) => t.id.equals(binding.localMessageId))).getSingle();
    final oldText = previous?.content ?? '';
    final offset = e['offset'] as int;
    final text = e['text'] as String;
    final chars = oldText.runes.toList();
    final oldMetadata = previous?.requestMetadata == null
        ? null
        : jsonDecode(previous!.requestMetadata!) as Map<String, dynamic>;
    final oldHistory = oldMetadata?['historyImport'] as Map<String, dynamic>?;
    final finished = oldHistory?['complete'] == true;
    final end = offset + text.runes.length;
    if (finished) {
      // Older imports have only complete=true. Pin their existing saved text
      // too; a new job must never reopen a finished historical message.
      final length = oldHistory!['finishedLength'] ?? chars.length;
      final hash = oldHistory['textHash'] ?? historyImportTextHash(oldText);
      if (length != chars.length || hash != historyImportTextHash(oldText)) {
        throw StateError('history_finished_integrity');
      }
      if (offset > length ||
          end > length ||
          e['final'] == true && end != length) {
        throw StateError('history_finished_length');
      }
      if (String.fromCharCodes(chars.skip(offset).take(end - offset)) != text) {
        throw StateError('history_finished_text');
      }
    } else if (e['final'] == true && end < chars.length) {
      throw StateError('history_finished_length');
    }
    if (offset > chars.length) {
      throw StateError('history_fragment_gap');
    }
    final repeated = offset < chars.length || previous != null && text.isEmpty;
    if (repeated &&
        String.fromCharCodes(chars.skip(offset).take(text.runes.length)) !=
            text) {
      throw StateError('history_fragment_conflict');
    }
    final knownRole = MessageRole.values
        .where((r) => r.name == e['role'])
        .firstOrNull;
    if (knownRole == null) {
      recordHistory(
        LogEvents.apiHistoryImportDegraded,
        fields: {
          'errorRuntimeType': LogValue.errorType(
            UnsupportedError('history_role'),
          ),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
    }
    final role = knownRole ?? MessageRole.system;
    final at = DateTime.fromMillisecondsSinceEpoch(e['at'] as int);
    if (previous != null &&
        (previous.role != role || binding!.relayCreatedAtMs != e['at'])) {
      throw StateError('history_message_conflict');
    }
    final metadata = jsonEncode({
      'historyImport': {
        if (finished)
          ...oldHistory!
        else ...{
          'role': e['role'],
          'at': e['at'],
          'unavailableMedia': e['unavailableMedia'],
          'complete': e['final'],
        },
        if (finished || e['final'] == true) ...{
          'finishedLength': repeated ? chars.length : end,
          'textHash': historyImportTextHash(
            repeated ? oldText : oldText + text,
          ),
        },
      },
    });
    if (previous == null) {
      final messageId = await _db
          .into(_db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversationId,
              content: text,
              hermesTextVisible: Value(
                ConversationUnread.hermesHasVisibleContent(text),
              ),
              role: role,
              status: MessageStatus.sent,
              createdAt: Value(at),
              requestMetadata: Value(metadata),
            ),
          );
      await _db
          .into(_db.hermesMessageBindings)
          .insert(
            HermesMessageBindingsCompanion.insert(
              channelBindingId: channelId,
              localMessageId: messageId,
              author: role == MessageRole.user
                  ? HermesMessageAuthor.user
                  : HermesMessageAuthor.assistant,
              direction: HermesMessageDirection.inbound,
              relayMessageId: Value(key),
              eventId: Value(e['id'] as String),
              relayCreatedAtMs: Value(e['at'] as int),
            ),
          );
    } else if (!repeated || finished || e['final'] == true) {
      await (_db.update(
        _db.messages,
      )..where((t) => t.id.equals(previous.id))).write(
        MessagesCompanion(
          content: Value(repeated ? oldText : oldText + text),
          hermesTextVisible: Value(
            ConversationUnread.hermesHasVisibleContent(
              repeated ? oldText : oldText + text,
            ),
          ),
          requestMetadata: Value(metadata),
        ),
      );
    }
  }

  /// The provider admits this only while its captured partition is ready.
  Future<void> backfillConversationIcons({bool Function()? callerIsCurrent}) =>
      _titleIcons.backfill(callerIsCurrent: callerIsCurrent);
}

bool _historyCursorEqual(dynamic a, dynamic b) =>
    a is Map &&
    b is Map &&
    a['after'] == b['after'] &&
    a['offset'] == b['offset'];

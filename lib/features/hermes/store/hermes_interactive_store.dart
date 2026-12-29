// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:drift/drift.dart';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../hermes_messenger.dart';
import '../hermes_interactive_messenger.dart';
import '../hermes_prompt.dart';
import '../hermes_rich_message.dart';
import '../hermes_transfer_queue.dart';
import 'hermes_store_context.dart';
import 'src/hermes_store_projections.dart';
import 'src/hermes_rich_message_projection_store.dart';
import 'src/hermes_interactive_store_hooks.dart';

/// Prompt and rich-message persistence on the repository's exact database owner.
final class HermesInteractiveStore {
  HermesInteractiveStore(this._context, this._hooks);

  late final _projection = HermesRichMessageProjectionStore(_context);

  final HermesStoreContext _context;
  final HermesInteractiveStoreHooks _hooks;
  AppDatabase get _db => _context.db;
  HermesAccountAuthority get _accountAuthority => _context.accountAuthority;
  DateTime Function() get _now => _context.now;
  String Function() get _clientMessageIdGenerator =>
      _context.clientMessageIdGenerator;
  String Function() get _promptAnswerIdGenerator =>
      _context.promptAnswerIdGenerator;
  Future<Conversation> Function(int, {bool allowDeleted})
  get _requireHermesConversation => _context.requireHermesConversation;
  void Function(String) get _validateId => _hooks.validateId;
  void Function(String) get _validateCanonicalUuid =>
      _hooks.validateCanonicalUuid;
  void Function(String) get _validateText => _hooks.validateText;
  Future<void> Function(int) get _requireConversationSendAllowed =>
      _hooks.requireConversationSendAllowed;
  Future<void> Function(int, DateTime) get _touchConversationForLocalQueue =>
      _hooks.touchConversationForLocalQueue;
  void Function(HermesRemoteEvent) get _validateRemoteEvent =>
      _hooks.validateRemoteEvent;
  Future<void> Function(
    HermesGatewayAccount,
    HermesRemoteEvent, {
    bool historicalReplay,
  })
  get _applyRemoteEvent => _hooks.applyRemoteEvent;

  /// Returns the route of the saved prompt without trusting a UI route hint.
  Future<int> promptConversationId(int localMessageId) async {
    final row = await _promptTargetQuery(
      localMessageId: localMessageId,
    ).getSingle();
    return row.readTable(_db.hermesChannelBindings).conversationId;
  }

  void _requirePromptMutationAuthority() {
    if (!_accountAuthority.terminal &&
        !_accountAuthority.authorizationRejected) {
      return;
    }
    throw const HermesMessengerException(
      HermesMessengerFailure.channelUnavailable,
    );
  }

  Future<HermesPromptAnswerTarget> loadPromptAnswerTarget(
    int promptLocalMessageId,
  ) async {
    if (promptLocalMessageId <= 0) {
      throw const HermesMessengerException(
        HermesMessengerFailure.remoteMessageNotFound,
      );
    }
    final row = await _promptTargetQuery(
      localMessageId: promptLocalMessageId,
    ).getSingleOrNull();
    if (row == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.remoteMessageNotFound,
      );
    }
    return _promptTargetFromRow(row);
  }

  Future<HermesPromptAnswerAttempt> preparePromptAnswer({
    required HermesPromptAnswerTarget target,
    required String optionId,
    required String deviceId,
    required String deviceGeneration,
  }) {
    _validateId(optionId);
    _validateCanonicalUuid(deviceId);
    _validateCanonicalUuid(deviceGeneration);
    _requirePromptMutationAuthority();
    return _db.transaction(() async {
      final row = await _promptTargetQuery(
        localMessageId: target.localMessageId,
      ).getSingleOrNull();
      if (row == null) {
        throw const HermesMessengerException(
          HermesMessengerFailure.remoteMessageNotFound,
        );
      }
      await _requireConversationSendAllowed(
        row.readTable(_db.hermesChannelBindings).conversationId,
      );
      final current = _promptTargetFromRow(row);
      if (!_samePromptTarget(current, target)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
        );
      }
      final gateway = row.readTable(_db.hermesGatewayAccounts);
      final promptRow = row.readTable(_db.hermesMessagePromptStates);
      final prompt = current.prompt;
      if (gateway.localDeviceId != deviceId ||
          gateway.deviceGeneration != deviceGeneration) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayDeviceMismatch,
        );
      }
      if (_promptRecoveryBlocked(row)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.recoveryBlocked,
        );
      }
      if (_promptChannelUnavailable(row)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.channelUnavailable,
        );
      }
      if (prompt.state != HermesPromptState.open ||
          prompt.ownerEvidence != HermesPromptOwnerEvidence.matching ||
          prompt.selectedOptionId != null ||
          !prompt.options.any((option) => option.id == optionId)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.invalidOutboxAction,
        );
      }
      _requirePromptMutationAuthority();

      final existing = _pendingAnswer(promptRow);
      if (existing != null &&
          (!hermesShownAnswerRetry ||
              existing.state == HermesPromptPendingState.sending ||
              existing.optionId != optionId ||
              existing.deviceId != deviceId ||
              existing.deviceGeneration != deviceGeneration)) {
        return _attempt(current, existing, claimed: false);
      }

      // An explicit retry reuses the original idempotency identity. A second
      // tap or an automatic recovery racing this transaction cannot claim it.
      final answerId = existing?.answerId ?? _promptAnswerIdGenerator();
      _validateCanonicalUuid(answerId);
      final attemptFence = promptRow.pendingAttemptFence + 1;
      final retryCount = existing == null ? 0 : existing.retryCount + 1;
      final hadAmbiguousAttempt = existing?.hadAmbiguousAttempt ?? false;
      await (_db.update(_db.hermesMessagePromptStates)..where(
            (table) => table.messageBindingId.equals(target.messageBindingId),
          ))
          .write(
            HermesMessagePromptStatesCompanion(
              pendingAnswerId: Value(answerId),
              pendingOptionId: Value(optionId),
              pendingDeviceId: Value(deviceId),
              pendingDeviceGeneration: Value(deviceGeneration),
              pendingState: const Value(HermesStoredPromptPendingState.sending),
              pendingAttemptFence: Value(attemptFence),
              pendingRetryCount: Value(retryCount),
              pendingHadAmbiguousAttempt: Value(hadAmbiguousAttempt),
              pendingReason: const Value(null),
              updatedAt: Value(_now()),
            ),
          );
      return HermesPromptAnswerAttempt(
        target: current,
        answerId: answerId,
        optionId: optionId,
        deviceId: deviceId,
        deviceGeneration: deviceGeneration,
        attemptFence: attemptFence,
        retryCount: retryCount,
        hadAmbiguousAttempt: hadAmbiguousAttempt,
        claimed: true,
      );
    });
  }

  Future<List<HermesPromptAnswerAttempt>> claimResumablePromptAnswers({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
  }) {
    _validateId(gatewayId);
    _validateCanonicalUuid(deviceId);
    _validateCanonicalUuid(deviceGeneration);
    _requirePromptMutationAuthority();
    return _db.transaction(() async {
      final prompts = _db.hermesMessagePromptStates;
      final bindings = _db.hermesMessageBindings;
      final messages = _db.messages;
      final channels = _db.hermesChannelBindings;
      final gateways = _db.hermesGatewayAccounts;
      final rows =
          await (_db.select(prompts).join([
                innerJoin(
                  bindings,
                  bindings.id.equalsExp(prompts.messageBindingId),
                ),
                innerJoin(
                  messages,
                  messages.id.equalsExp(bindings.localMessageId),
                ),
                innerJoin(
                  channels,
                  channels.id.equalsExp(bindings.channelBindingId),
                ),
                innerJoin(
                  gateways,
                  gateways.id.equalsExp(channels.gatewayAccountId),
                ),
              ])..where(
                gateways.gatewayId.equals(gatewayId) &
                    gateways.localDeviceId.equals(deviceId) &
                    gateways.deviceGeneration.equals(deviceGeneration) &
                    prompts.pendingAnswerId.isNotNull() &
                    prompts.pendingDeviceId.equals(deviceId) &
                    prompts.pendingDeviceGeneration.equals(deviceGeneration) &
                    prompts.restoreQuarantined.equals(false) &
                    messages.isDeleted.equals(false),
              ))
              .get();

      final attempts = <HermesPromptAnswerAttempt>[];
      for (final row in rows) {
        final gateway = row.readTable(gateways);
        final channel = row.readTable(channels);
        final promptRow = row.readTable(prompts);
        if (gateway.recoveryState != HermesRecoveryState.normal ||
            gateway.restoredAwaitingRecipient ||
            gateway.availability == HermesGatewayAvailability.unavailable ||
            channel.availability == HermesChannelAvailability.archived ||
            channel.availability == HermesChannelAvailability.missing) {
          continue;
        }
        final isUnknown =
            promptRow.pendingState ==
            HermesStoredPromptPendingState.submitUnknown;
        final recoverableFailure =
            promptRow.pendingState == HermesStoredPromptPendingState.failed &&
            (promptRow.pendingReason ==
                    HermesStoredPromptPendingReason.staleCapabilityProfile ||
                promptRow.pendingReason ==
                    HermesStoredPromptPendingReason.deviceGenerationMismatch);
        final locallyUnsent =
            promptRow.pendingState == HermesStoredPromptPendingState.failed &&
            promptRow.pendingReason ==
                HermesStoredPromptPendingReason.localAdmissionInvalidated;
        final consumesReplay = isUnknown || recoverableFailure;
        if ((!consumesReplay || promptRow.pendingRetryCount != 0) &&
            (!locallyUnsent || promptRow.pendingRetryCount > 1)) {
          continue;
        }

        final pending = _pendingAnswer(promptRow);
        if (pending == null) {
          throw const HermesMessengerException(
            HermesMessengerFailure.inconsistentRemoteEvent,
          );
        }
        final target = _promptTargetFromRow(row);
        if (locallyUnsent && pending.retryCount == 0) {
          final prompt = target.prompt;
          if (prompt.state != HermesPromptState.open ||
              prompt.ownerEvidence != HermesPromptOwnerEvidence.matching ||
              prompt.selectedOptionId != null ||
              !prompt.options.any((option) => option.id == pending.optionId)) {
            continue;
          }
        }
        final nextFence = pending.attemptFence + 1;
        final nextRetryCount = locallyUnsent ? pending.retryCount : 1;
        _requirePromptMutationAuthority();
        final changed =
            await (_db.update(prompts)..where(
                  (table) =>
                      table.messageBindingId.equals(
                        promptRow.messageBindingId,
                      ) &
                      table.pendingAttemptFence.equals(pending.attemptFence) &
                      table.pendingRetryCount.equals(pending.retryCount) &
                      table.pendingState.equalsValue(promptRow.pendingState!),
                ))
                .write(
                  HermesMessagePromptStatesCompanion(
                    pendingState: const Value(
                      HermesStoredPromptPendingState.sending,
                    ),
                    pendingAttemptFence: Value(nextFence),
                    pendingRetryCount: Value(nextRetryCount),
                    pendingReason: const Value(null),
                    updatedAt: Value(_now()),
                  ),
                );
        if (changed != 1) continue;
        attempts.add(
          HermesPromptAnswerAttempt(
            target: target,
            answerId: pending.answerId,
            optionId: pending.optionId,
            deviceId: pending.deviceId,
            deviceGeneration: pending.deviceGeneration,
            attemptFence: nextFence,
            retryCount: nextRetryCount,
            hadAmbiguousAttempt: pending.hadAmbiguousAttempt,
            claimed: true,
          ),
        );
      }
      return List.unmodifiable(attempts);
    });
  }

  Future<bool> finishPromptAnswerAttempt(
    HermesPromptAnswerAttempt attempt,
    HermesPromptAnswerOutcome outcome,
  ) {
    _validateId(attempt.target.gatewayId);
    _validateId(attempt.target.channelId);
    _validateId(attempt.target.promptMessageId);
    _validateCanonicalUuid(attempt.answerId);
    _requirePromptMutationAuthority();
    return _db.transaction(() async {
      final row = await _promptTargetQuery(
        localMessageId: attempt.target.localMessageId,
      ).getSingleOrNull();
      if (row == null) return false;
      final target = _promptTargetFromRow(row);
      if (!_samePromptTarget(target, attempt.target)) return false;
      final promptRow = row.readTable(_db.hermesMessagePromptStates);
      if (promptRow.pendingAnswerId != attempt.answerId ||
          promptRow.pendingOptionId != attempt.optionId ||
          promptRow.pendingDeviceId != attempt.deviceId ||
          promptRow.pendingDeviceGeneration != attempt.deviceGeneration) {
        return false;
      }
      _requirePromptMutationAuthority();

      if (outcome.kind == HermesPromptAnswerOutcomeKind.accepted) {
        final eventId = outcome.eventId;
        final sequence = outcome.sequence;
        if (eventId == null || sequence == null || sequence <= 0) {
          throw const HermesMessengerException(
            HermesMessengerFailure.inconsistentRemoteEvent,
          );
        }
        _validateId(eventId);
        final advancesProjection = sequence > promptRow.appliedSequence;
        await (_db.update(_db.hermesMessagePromptStates)..where(
              (table) =>
                  table.messageBindingId.equals(promptRow.messageBindingId),
            ))
            .write(
              HermesMessagePromptStatesCompanion(
                appliedEventId: advancesProjection
                    ? Value(eventId)
                    : const Value.absent(),
                appliedSequence: advancesProjection
                    ? Value(sequence)
                    : const Value.absent(),
                serverState: advancesProjection
                    ? const Value(HermesStoredPromptState.submitted)
                    : const Value.absent(),
                selectedOptionId: advancesProjection
                    ? Value(attempt.optionId)
                    : const Value.absent(),
                pendingAnswerId: const Value(null),
                pendingOptionId: const Value(null),
                pendingDeviceId: const Value(null),
                pendingDeviceGeneration: const Value(null),
                pendingState: const Value(null),
                pendingRetryCount: const Value(0),
                pendingHadAmbiguousAttempt: const Value(false),
                pendingReason: const Value(null),
                updatedAt: Value(_now()),
              ),
            );
        return true;
      }

      if (promptRow.pendingAttemptFence != attempt.attemptFence) return false;
      final wasAmbiguous =
          promptRow.pendingHadAmbiguousAttempt || attempt.hadAmbiguousAttempt;
      if (outcome.kind == HermesPromptAnswerOutcomeKind.notSent) {
        await (_db.update(_db.hermesMessagePromptStates)..where(
              (table) =>
                  table.messageBindingId.equals(promptRow.messageBindingId),
            ))
            .write(
              HermesMessagePromptStatesCompanion(
                pendingState: const Value(
                  HermesStoredPromptPendingState.failed,
                ),
                pendingReason: const Value(
                  HermesStoredPromptPendingReason.localAdmissionInvalidated,
                ),
                updatedAt: Value(_now()),
              ),
            );
        return true;
      }
      if (outcome.kind == HermesPromptAnswerOutcomeKind.unknown ||
          wasAmbiguous) {
        await (_db.update(_db.hermesMessagePromptStates)..where(
              (table) =>
                  table.messageBindingId.equals(promptRow.messageBindingId),
            ))
            .write(
              HermesMessagePromptStatesCompanion(
                pendingState: const Value(
                  HermesStoredPromptPendingState.submitUnknown,
                ),
                pendingHadAmbiguousAttempt: const Value(true),
                pendingReason: const Value(
                  HermesStoredPromptPendingReason.ambiguousTransport,
                ),
                updatedAt: Value(_now()),
              ),
            );
        return true;
      }

      final reason = outcome.failureReason;
      if (reason == null) {
        throw const HermesMessengerException(
          HermesMessengerFailure.invalidOutboxAction,
        );
      }
      await (_db.update(_db.hermesMessagePromptStates)..where(
            (table) =>
                table.messageBindingId.equals(promptRow.messageBindingId),
          ))
          .write(
            HermesMessagePromptStatesCompanion(
              pendingState: const Value(HermesStoredPromptPendingState.failed),
              pendingReason: Value(_storedFailureReason(reason)),
              serverState: outcome.promptOutdated
                  ? const Value(HermesStoredPromptState.outdated)
                  : const Value.absent(),
              updatedAt: Value(_now()),
            ),
          );
      return true;
    });
  }

  Future<void> recoverInterruptedPromptAnswers() async {
    final rows =
        await (_db.select(_db.hermesMessagePromptStates)..where(
              (table) => table.pendingState.equalsValue(
                HermesStoredPromptPendingState.sending,
              ),
            ))
            .get();
    if (rows.isEmpty) return;
    await _db.transaction(() async {
      for (final row in rows) {
        await (_db.update(_db.hermesMessagePromptStates)..where(
              (table) =>
                  table.messageBindingId.equals(row.messageBindingId) &
                  table.pendingAttemptFence.equals(row.pendingAttemptFence) &
                  table.pendingState.equalsValue(
                    HermesStoredPromptPendingState.sending,
                  ),
            ))
            .write(
              HermesMessagePromptStatesCompanion(
                pendingState: const Value(
                  HermesStoredPromptPendingState.submitUnknown,
                ),
                pendingAttemptFence: Value(row.pendingAttemptFence + 1),
                pendingHadAmbiguousAttempt: const Value(true),
                pendingReason: const Value(
                  HermesStoredPromptPendingReason.ambiguousTransport,
                ),
                updatedAt: Value(_now()),
              ),
            );
      }
    });
  }

  Future<void> _applyPromptEventProjection(
    int messageBindingId,
    HermesRemoteEvent event,
  ) async {
    final prompt = event.prompt;
    if (prompt == null) return;
    final binding = await (_db.select(
      _db.hermesMessageBindings,
    )..where((table) => table.id.equals(messageBindingId))).getSingleOrNull();
    if (binding == null) return;
    final message =
        await (_db.select(_db.messages)
              ..where((table) => table.id.equals(binding.localMessageId)))
            .getSingleOrNull();
    if (message == null || message.isDeleted) return;

    final existing =
        await (_db.select(_db.hermesMessagePromptStates)..where(
              (table) => table.messageBindingId.equals(messageBindingId),
            ))
            .getSingleOrNull();
    var refreshesVersion = false;
    if (existing != null) {
      if (event.sequence < existing.appliedSequence) return;
      if (event.sequence == existing.appliedSequence &&
          existing.appliedEventId != event.eventId) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
        );
      }
      // Versions are content hashes, not counters. Only a newer authoritative
      // event after a definitive outdated refusal can replace reviewed content.
      refreshesVersion =
          event.sequence > existing.appliedSequence &&
          prompt.promptVersion != null &&
          prompt.promptVersion != _decodePromptVersion(existing.optionsJson) &&
          existing.serverState == HermesStoredPromptState.outdated &&
          existing.pendingState == HermesStoredPromptPendingState.failed &&
          existing.pendingReason ==
              HermesStoredPromptPendingReason.knownRejection &&
          prompt.state == HermesPromptState.open;
      if (existing.promptId != prompt.promptId ||
          existing.kind.name != prompt.kind.name ||
          (!refreshesVersion &&
              (existing.body != prompt.body ||
                  existing.optionsJson !=
                      _encodePromptOptions(
                        prompt.options,
                        promptVersion: prompt.promptVersion,
                        multiSelect: prompt.multiSelect,
                      )))) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
        );
      }
    }
    final companion = HermesMessagePromptStatesCompanion(
      messageBindingId: Value(messageBindingId),
      appliedEventId: Value(event.eventId),
      appliedSequence: Value(event.sequence),
      promptId: Value(prompt.promptId),
      kind: Value(_storedPromptKind(prompt.kind)),
      body: Value(prompt.body),
      optionsJson: Value(
        _encodePromptOptions(
          prompt.options,
          promptVersion: prompt.promptVersion,
          multiSelect: prompt.multiSelect,
        ),
      ),
      serverState: Value(_storedPromptState(prompt.state)),
      ownerEvidence: Value(_storedOwnerEvidence(prompt.ownerEvidence)),
      selectedOptionId: Value(prompt.selectedOptionId),
      pendingAnswerId: refreshesVersion
          ? const Value(null)
          : const Value.absent(),
      pendingOptionId: refreshesVersion
          ? const Value(null)
          : const Value.absent(),
      pendingDeviceId: refreshesVersion
          ? const Value(null)
          : const Value.absent(),
      pendingDeviceGeneration: refreshesVersion
          ? const Value(null)
          : const Value.absent(),
      pendingState: refreshesVersion ? const Value(null) : const Value.absent(),
      pendingRetryCount: refreshesVersion
          ? const Value(0)
          : const Value.absent(),
      pendingHadAmbiguousAttempt: refreshesVersion
          ? const Value(false)
          : const Value.absent(),
      pendingReason: refreshesVersion
          ? const Value(null)
          : const Value.absent(),
      updatedAt: Value(_now()),
    );
    if (existing == null) {
      await _db.into(_db.hermesMessagePromptStates).insert(companion);
    } else {
      await (_db.update(_db.hermesMessagePromptStates)
            ..where((table) => table.messageBindingId.equals(messageBindingId)))
          .write(companion);
    }
  }

  Future<void> applyHermesEventProjections(
    int messageBindingId,
    HermesRemoteEvent event,
  ) async {
    await _applyRichEventProjection(messageBindingId, event);
    await _applyPromptEventProjection(messageBindingId, event);
  }

  JoinedSelectStatement<HasResultSet, dynamic> _promptTargetQuery({
    required int localMessageId,
  }) {
    final messages = _db.messages;
    final bindings = _db.hermesMessageBindings;
    final prompts = _db.hermesMessagePromptStates;
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    return _db.select(messages).join([
      innerJoin(bindings, bindings.localMessageId.equalsExp(messages.id)),
      innerJoin(prompts, prompts.messageBindingId.equalsExp(bindings.id)),
      innerJoin(channels, channels.id.equalsExp(bindings.channelBindingId)),
      innerJoin(gateways, gateways.id.equalsExp(channels.gatewayAccountId)),
    ])..where(
      messages.id.equals(localMessageId) & messages.isDeleted.equals(false),
    );
  }

  bool _promptRecoveryBlocked(TypedResult row) {
    final gateway = row.readTable(_db.hermesGatewayAccounts);
    return gateway.recoveryState != HermesRecoveryState.normal ||
        gateway.restoredAwaitingRecipient ||
        row.readTable(_db.hermesMessagePromptStates).restoreQuarantined;
  }

  bool _promptChannelUnavailable(TypedResult row) {
    final channel = row.readTable(_db.hermesChannelBindings);
    return row.readTable(_db.hermesGatewayAccounts).availability ==
            HermesGatewayAvailability.unavailable ||
        channel.availability == HermesChannelAvailability.archived ||
        channel.availability == HermesChannelAvailability.missing;
  }

  HermesPromptAnswerTarget _promptTargetFromRow(TypedResult row) {
    final message = row.readTable(_db.messages);
    final binding = row.readTable(_db.hermesMessageBindings);
    final prompt = row.readTable(_db.hermesMessagePromptStates);
    final channel = row.readTable(_db.hermesChannelBindings);
    final gateway = row.readTable(_db.hermesGatewayAccounts);
    final relayMessageId = binding.relayMessageId;
    if (relayMessageId == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.remoteMessageNotFound,
      );
    }
    return HermesPromptAnswerTarget(
      localMessageId: message.id,
      messageBindingId: binding.id,
      gatewayId: gateway.gatewayId,
      channelId: channel.channelId,
      promptMessageId: relayMessageId,
      prompt: _promptFromRow(prompt),
      appliedSequence: prompt.appliedSequence,
      localPreparationReady:
          !_promptRecoveryBlocked(row) && !_promptChannelUnavailable(row),
    );
  }

  bool _samePromptTarget(
    HermesPromptAnswerTarget left,
    HermesPromptAnswerTarget right,
  ) =>
      left.localMessageId == right.localMessageId &&
      left.messageBindingId == right.messageBindingId &&
      left.gatewayId == right.gatewayId &&
      left.channelId == right.channelId &&
      left.promptMessageId == right.promptMessageId &&
      left.prompt.promptId == right.prompt.promptId &&
      left.prompt.promptVersion == right.prompt.promptVersion;

  HermesPromptAnswerAttempt _attempt(
    HermesPromptAnswerTarget target,
    HermesPendingPromptAnswer answer, {
    required bool claimed,
  }) => HermesPromptAnswerAttempt(
    target: target,
    answerId: answer.answerId,
    optionId: answer.optionId,
    deviceId: answer.deviceId,
    deviceGeneration: answer.deviceGeneration,
    attemptFence: answer.attemptFence,
    retryCount: answer.retryCount,
    hadAmbiguousAttempt: answer.hadAmbiguousAttempt,
    claimed: claimed,
  );

  HermesPrompt _promptFromRow(HermesMessagePromptState row) =>
      promptFromRow(row);

  HermesPendingPromptAnswer? _pendingAnswer(HermesMessagePromptState row) =>
      pendingAnswer(row);

  String _encodePromptOptions(
    List<HermesPromptOption> options, {
    String? promptVersion,
    bool? multiSelect,
  }) {
    if (!isValidHermesPromptOptions(
      options.last.id == 'other'
          ? HermesPromptKind.clarify
          : HermesPromptKind.approval,
      options,
      multiSelect: multiSelect,
    )) {
      throw const HermesMessengerException(
        HermesMessengerFailure.inconsistentRemoteEvent,
      );
    }
    final encodedOptions = [
      for (final option in options)
        {
          'id': option.id,
          'label': option.label,
          if (option.style != null) 'style': option.style!.name,
        },
    ];
    if (promptVersion == null) return jsonEncode(encodedOptions);
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(promptVersion)) {
      throw const HermesMessengerException(
        HermesMessengerFailure.inconsistentRemoteEvent,
      );
    }
    return jsonEncode({
      'promptVersion': promptVersion,
      'multiSelect': ?multiSelect,
      'options': encodedOptions,
    });
  }

  String? _decodePromptVersion(String encoded) => decodePromptVersion(encoded);

  HermesStoredPromptKind _storedPromptKind(HermesPromptKind value) =>
      HermesStoredPromptKind.values.byName(value.name);

  HermesStoredPromptState _storedPromptState(HermesPromptState value) =>
      HermesStoredPromptState.values.byName(value.name);

  HermesStoredPromptOwnerEvidence _storedOwnerEvidence(
    HermesPromptOwnerEvidence value,
  ) => HermesStoredPromptOwnerEvidence.values.byName(value.name);

  HermesStoredPromptPendingReason _storedFailureReason(
    HermesPromptAnswerFailureReason value,
  ) => HermesStoredPromptPendingReason.values.byName(value.name);

  /// Repairs only an invalidated prompt from an authenticated historical page.
  /// Receive/ACK receipts stay owned by the normal catch-up path.
  Future<bool> applyOutdatedPromptRefresh(
    HermesPromptAnswerAttempt attempt,
    HermesRemoteEvent event,
  ) => _db.transaction(() async {
    _requirePromptMutationAuthority();
    final row = await _promptTargetQuery(
      localMessageId: attempt.target.localMessageId,
    ).getSingleOrNull();
    if (row == null) return false;
    final current = _promptTargetFromRow(row);
    final stored = row.readTable(_db.hermesMessagePromptStates);
    final gateway = row.readTable(_db.hermesGatewayAccounts);
    if (!_samePromptTarget(current, attempt.target) ||
        stored.serverState != HermesStoredPromptState.outdated ||
        stored.pendingState != HermesStoredPromptPendingState.failed ||
        stored.pendingReason !=
            HermesStoredPromptPendingReason.knownRejection ||
        stored.pendingAnswerId != attempt.answerId ||
        gateway.localDeviceId != attempt.deviceId ||
        gateway.deviceGeneration != attempt.deviceGeneration ||
        event.kind != HermesRemoteEventKind.edit ||
        event.channelId != current.channelId ||
        event.relayMessageId != current.promptMessageId ||
        event.sequence <= stored.appliedSequence ||
        event.prompt?.state != HermesPromptState.open ||
        event.prompt?.promptVersion == current.prompt.promptVersion) {
      return false;
    }
    _validateRemoteEvent(event);
    await _applyRemoteEvent(gateway, event, historicalReplay: true);
    final refreshed = await loadPromptAnswerTarget(current.localMessageId);
    return refreshed.prompt.promptVersion == event.prompt!.promptVersion &&
        refreshed.prompt.pendingAnswer == null;
  });

  Future<HermesPromptAnswerAttempt?> loadPendingPromptAnswerReceipt({
    required String gatewayId,
    required String promptMessageId,
  }) async {
    final bindings = await (_db.select(
      _db.hermesMessageBindings,
    )..where((table) => table.relayMessageId.equals(promptMessageId))).get();
    for (final binding in bindings) {
      final row = await _promptTargetQuery(
        localMessageId: binding.localMessageId,
      ).getSingleOrNull();
      if (row == null) continue;
      final target = _promptTargetFromRow(row);
      final pending = target.prompt.pendingAnswer;
      if (target.gatewayId == gatewayId && pending != null) {
        return _attempt(target, pending, claimed: false);
      }
    }
    return null;
  }

  HermesTranscriptWindow openTranscriptWindow(int conversationId, int size) =>
      _projection.openTranscriptWindow(conversationId, size);

  Stream<List<HermesConversationMessage>> watchRichConversationMessages(
    int conversationId, {
    int? limit,
  }) => _projection.watchRichConversationMessages(conversationId, limit: limit);

  Future<HermesConversationBinding> loadConversationBinding(
    int conversationId,
  ) async {
    await _requireHermesConversation(conversationId);
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    final row = await (_db.select(channels).join(
      [innerJoin(gateways, gateways.id.equalsExp(channels.gatewayAccountId))],
    )..where(channels.conversationId.equals(conversationId))).getSingleOrNull();
    if (row == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.channelNotFound,
      );
    }
    return HermesConversationBinding(
      conversationId: conversationId,
      gatewayId: row.readTable(gateways).gatewayId,
      channelId: row.readTable(channels).channelId,
    );
  }

  Future<HermesQueuedText> queueReply({
    required int conversationId,
    required int targetLocalMessageId,
    required String text,
  }) {
    final transferOwner = HermesQueueTransferOwner.capture();
    _validateText(text);
    _accountAuthority.requireFreshMessageAdmission();
    final clientMessageId = _clientMessageIdGenerator();
    _validateId(clientMessageId);

    return _db.transaction(() async {
      await _requireHermesConversation(conversationId);
      await _requireConversationSendAllowed(conversationId);
      final channel =
          await (_db.select(_db.hermesChannelBindings)
                ..where((table) => table.conversationId.equals(conversationId)))
              .getSingleOrNull();
      if (channel == null) {
        throw const HermesMessengerException(
          HermesMessengerFailure.channelNotFound,
        );
      }
      final gateway =
          await (_db.select(_db.hermesGatewayAccounts)
                ..where((table) => table.id.equals(channel.gatewayAccountId)))
              .getSingle();
      if (gateway.recoveryState != HermesRecoveryState.normal ||
          gateway.restoredAwaitingRecipient) {
        throw const HermesMessengerException(
          HermesMessengerFailure.recoveryBlocked,
        );
      }
      if (gateway.availability == HermesGatewayAvailability.unavailable ||
          channel.availability == HermesChannelAvailability.archived ||
          channel.availability == HermesChannelAvailability.missing) {
        throw const HermesMessengerException(
          HermesMessengerFailure.channelUnavailable,
        );
      }
      final target = await _resolveReplyTarget(
        channelBindingId: channel.id,
        conversationId: conversationId,
        localMessageId: targetLocalMessageId,
      );
      final replyToRelayMessageId = target.relayMessageId;
      if (replyToRelayMessageId == null) {
        throw const HermesMessengerException(
          HermesMessengerFailure.replyTargetUnavailable,
        );
      }
      _accountAuthority.requireFreshMessageAdmission();

      transferOwner?.requireRoute(
        gateway.gatewayId,
        channel.channelId,
        gateway.localDeviceId,
        gateway.deviceGeneration,
      );
      final now = _now();
      final localMessageId = await _db
          .into(_db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversationId,
              content: text,
              role: MessageRole.user,
              status: MessageStatus.sending,
              createdAt: Value(now),
              syncId: const Value(null),
              pendingSync: const Value(false),
            ),
          );
      final messageBindingId = await _db
          .into(_db.hermesMessageBindings)
          .insert(
            HermesMessageBindingsCompanion.insert(
              channelBindingId: channel.id,
              localMessageId: localMessageId,
              author: HermesMessageAuthor.user,
              direction: HermesMessageDirection.outbound,
              clientMessageId: Value(clientMessageId),
              createdAt: Value(now),
              updatedAt: Value(now),
            ),
          );
      await _db
          .into(_db.hermesMessageRichStates)
          .insert(
            HermesMessageRichStatesCompanion.insert(
              messageBindingId: Value(messageBindingId),
              replyToRelayMessageId: Value(replyToRelayMessageId),
              updatedAt: Value(now),
            ),
          );
      await _db
          .into(_db.hermesOutboxItems)
          .insert(
            HermesOutboxItemsCompanion.insert(
              messageBindingId: messageBindingId,
              createdAt: Value(now),
              updatedAt: Value(now),
            ),
          );
      await _touchConversationForLocalQueue(conversationId, now);
      transferOwner?.requireRoute(
        gateway.gatewayId,
        channel.channelId,
        gateway.localDeviceId,
        gateway.deviceGeneration,
      );
      return HermesQueuedText(
        localMessageId: localMessageId,
        clientMessageId: clientMessageId,
      );
    });
  }

  Future<HermesMessageBinding> _resolveReplyTarget({
    required int channelBindingId,
    required int conversationId,
    required int localMessageId,
  }) async {
    final bindings = _db.hermesMessageBindings;
    final messages = _db.messages;
    final row =
        await (_db.select(bindings).join([
              innerJoin(
                messages,
                messages.id.equalsExp(bindings.localMessageId),
              ),
            ])..where(
              bindings.channelBindingId.equals(channelBindingId) &
                  bindings.localMessageId.equals(localMessageId) &
                  messages.conversationId.equals(conversationId) &
                  messages.isDeleted.equals(false),
            ))
            .getSingleOrNull();
    if (row == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.replyTargetUnavailable,
      );
    }
    final message = row.readTable(messages);
    final binding = row.readTable(bindings);
    if (message.conversationId != conversationId ||
        binding.relayMessageId == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.replyTargetUnavailable,
      );
    }
    return binding;
  }

  Future<HermesMessageBinding> resolveReplyTargetByRelayId({
    required int channelBindingId,
    required int conversationId,
    required String relayMessageId,
  }) async {
    final bindings = _db.hermesMessageBindings;
    final messages = _db.messages;
    final row =
        await (_db.select(bindings).join([
              innerJoin(
                messages,
                messages.id.equalsExp(bindings.localMessageId),
              ),
            ])..where(
              bindings.channelBindingId.equals(channelBindingId) &
                  bindings.relayMessageId.equals(relayMessageId) &
                  messages.conversationId.equals(conversationId) &
                  messages.isDeleted.equals(false),
            ))
            .getSingleOrNull();
    if (row == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.replyTargetUnavailable,
      );
    }
    return row.readTable(bindings);
  }

  Future<void> _applyRichEventProjection(
    int messageBindingId,
    HermesRemoteEvent event,
  ) async {
    final metadata = event.metadata;
    if (metadata == null) return;
    final existing =
        await (_db.select(_db.hermesMessageRichStates)..where(
              (table) => table.messageBindingId.equals(messageBindingId),
            ))
            .getSingleOrNull();
    if (existing != null && existing.appliedSequence != null) {
      if (event.sequence < existing.appliedSequence!) return;
      if (event.sequence == existing.appliedSequence! &&
          existing.appliedEventId != event.eventId) {
        throw const HermesMessengerException(
          HermesMessengerFailure.inconsistentRemoteEvent,
        );
      }
    }

    final sameEvent = existing?.appliedSequence == event.sequence;
    final preserveRicherTextFormat =
        sameEvent &&
        existing?.textFormat == HermesTextFormat.markdown &&
        metadata.textFormat == HermesTextFormat.plain;
    final reply = metadata.replyToRelayMessageId;
    final reactions = metadata.reactions;
    final companion = HermesMessageRichStatesCompanion(
      messageBindingId: Value(messageBindingId),
      appliedEventId: Value(event.eventId),
      appliedSequence: Value(event.sequence),
      textFormat: preserveRicherTextFormat
          ? const Value.absent()
          : Value(metadata.textFormat),
      replyToRelayMessageId: reply.isPresent
          ? Value(reply.value)
          : const Value.absent(),
      reactionsJson: reactions.isPresent
          ? Value(_encodeHermesReactions(reactions.value ?? const []))
          : const Value.absent(),
      updatedAt: Value(_now()),
    );
    if (existing == null) {
      await _db.into(_db.hermesMessageRichStates).insert(companion);
    } else {
      await (_db.update(_db.hermesMessageRichStates)
            ..where((table) => table.messageBindingId.equals(messageBindingId)))
          .write(companion);
    }
  }

  String _encodeHermesReactions(List<HermesReaction> reactions) {
    validateHermesReactionSnapshot(reactions);
    return jsonEncode([
      for (final reaction in reactions)
        {'actor': reaction.actor.name, 'emoji': reaction.emoji},
    ]);
  }
}

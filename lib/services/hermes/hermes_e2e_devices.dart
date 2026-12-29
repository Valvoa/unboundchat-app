// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';

import '../../features/e2e/application/devices_controller.dart';
import '../e2e/protocol/protocol.dart';
import '../e2e/protocol/trusted_add_code.dart';
import '../e2e/device_profiles.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../e2e/add_code_survivor.dart';
import '../e2e/trusted_add_auto_survivor.dart';
import '../e2e/trusted_add_auto_relay.dart';
import 'hermes_e2e_device_port.dart';
import 'hermes_e2e_gateway.dart' show HermesE2eRemoteRefusal;

/// Owner-authorized rotation with bounded waits and reconcilable unknown results.
/// Unresponsive survivors never receive invented replacement key material.
final class HermesE2eDevices
    implements
        E2eDeviceActions,
        E2eTrustedDeviceActions,
        E2eDeviceProfileActions {
  HermesE2eDevices({
    required this.store,
    required this.keys,
    required this.gateway,
    required this.commitAndReconnect,
    this.readLocalProfile = readLocalDeviceProfile,
    this.revokeDeadline = const Duration(seconds: 50),
    this.addAutoEnabled = trustedAddAutoEnabled,
  });
  final Duration revokeDeadline;
  final bool addAutoEnabled;
  final SecureProtocolStore store;
  final BindingKeys keys;
  final Future<HermesE2eDevicePort> Function() gateway;
  final Future<void> Function(Map<String, dynamic> body) commitAndReconnect;
  final Future<LocalDeviceProfile> Function() readLocalProfile;
  Future<LocalDeviceProfile?>? _localProfile;
  Future<void>? _profileRefresh;
  Map<String, DeviceProfile> _profiles = const {};
  DateTime? _profileSnapshotAt;

  @override
  Future<void> refreshProfiles() => _profileRefresh ??= _refreshProfiles()
      .whenComplete(() => _profileRefresh = null);

  Future<void> _refreshProfiles() async {
    // The protected metadata survives a failed read; live presence does not.
    _profiles = const {};
    _profileSnapshotAt = null;
    AppLogger.instance.event(
      LogEvents.apiDeviceProfilesStarted,
      fields: {'stage': LogValue.token('refresh')},
    );
    _localProfile = loadLocalDeviceProfile(readLocalProfile);
    try {
      final actor = await gateway();
      if (actor case final HermesE2eDeviceProfilesPort port) {
        final profiles = await port.loadDeviceProfiles();
        final local = await _localProfile;
        await store.transaction((s) async {
          final self = await keys.publicDevice();
          final byId = {for (final p in profiles) p.id: p};
          final cached = {
            for (final raw in s['deviceProfiles'] as List? ?? [])
              raw['id'] as String: protocolMap(raw),
          };
          final view = <String, dynamic>{};
          for (final raw in s['list']['body']['devices']) {
            final id = raw['id'] as String;
            final profile = byId[id];
            final previous = cached[id];
            view[id] = {
              if (previous?['signKey'] == raw['sign_key'])
                ...protocolMap(previous),
              'id': id,
              'signKey': raw['sign_key'],
              if (profile?.name != null) 'name': profile!.name,
              if (profile?.platform != null) 'platform': profile!.platform,
              if (profile?.addedAt != null)
                'added_at': profile!.addedAt!.millisecondsSinceEpoch,
              if (profile?.lastSeenAt != null)
                'last_seen_at': profile!.lastSeenAt!.millisecondsSinceEpoch,
              if (id == self['id'] && local != null) ...local.toJson(),
            };
          }
          // This is the existing protected per-binding record. No metadata is
          // sent to the membership list, relay, database or diagnostics.
          if (canonicalString(view.values.toList()) !=
              canonicalString(cached.values.toList())) {
            s['deviceProfiles'] = view.values.toList();
          }
        });
        _profiles = {for (final profile in profiles) profile.id: profile};
        _profileSnapshotAt = DateTime.now();
        AppLogger.instance.event(
          LogEvents.apiDeviceProfilesOk,
          fields: {
            'stage': LogValue.token('refresh'),
            'count': LogValue.count(profiles.length),
          },
        );
      } else {
        deviceProfilesUnsupported();
      }
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiDeviceProfilesTimedOut
            : LogEvents.apiDeviceProfilesDegraded,
        fields: deviceProfileFailureFields(error, 'connect'),
      );
    }
  }

  @override
  Future<List<E2eDeviceRow>> load() async {
    final state = await store.readSnapshot();
    if (state['mode'] != 'e2e_v1') {
      protocolFail('downgrade_refused');
    }
    final self = await keys.publicDevice();
    final cached = {
      for (final raw in state['deviceProfiles'] as List? ?? [])
        raw['id'] as String: protocolMap(raw),
    };
    final profiles = <String, DeviceProfile>{};
    for (final raw in state['list']['body']['devices']) {
      final entry = cached[raw['id']];
      if (entry?['signKey'] != raw['sign_key']) continue;
      profiles[raw['id']] = DeviceProfile.fromJson({
        ...protocolMap(entry)..remove('signKey'),
      });
    }
    final localRead = _localProfile ??= loadLocalDeviceProfile(
      readLocalProfile,
    );
    // Cached rows must not wait on a fresh plugin lookup; enrichment publishes
    // the updated local profile after the first projection is already usable.
    final local = profiles.isEmpty ? await localRead : null;
    Map<String, dynamic>? enrollment(dynamic device) {
      final saved = state['r7DeviceMetadata']?[device['id']];
      if (saved == null ||
          saved['body']['device']['sign_key'] != device['sign_key']) {
        return null;
      }
      return protocolMap(saved['body']);
    }

    Future<String?> addingFingerprint(String? endpoint) async {
      if (endpoint == null) return null;
      for (final list in [
        state['list'],
        ...(state['r7VerifiedLists'] as List? ?? []).reversed,
      ]) {
        final members = (list['body']['devices'] as List).where(
          (d) => d['id'] == endpoint,
        );
        if (members.isNotEmpty) {
          return hex(await sha256(unhex(members.single['sign_key'] as String)));
        }
      }
      return null;
    }

    final rows = [
      for (final raw in state['list']['body']['devices'])
        E2eDeviceRow(
          id: raw['id'] as String,
          fingerprint: hex(await sha256(unhex(raw['sign_key'] as String))),
          current: raw['id'] == self['id'],
          membershipHash: state['listHash'] as String,
          presenceFresh: _profiles.containsKey(raw['id']),
          name: raw['id'] == self['id']
              ? local?.name ?? profiles[raw['id']]?.name
              : profiles[raw['id']]?.name ??
                    enrollment(raw)?['name'] as String?,
          platform: raw['id'] == self['id']
              ? local?.platform ?? profiles[raw['id']]?.platform
              : profiles[raw['id']]?.platform ??
                    enrollment(raw)?['platform'] as String?,
          addedAt: enrollment(raw) == null
              ? profiles[raw['id']]?.addedAt
              : DateTime.fromMillisecondsSinceEpoch(
                  enrollment(raw)!['added_at'],
                ),
          addedBy: enrollment(raw)?['added_by'] as String?,
          addedFromDevice: profiles[enrollment(raw)?['added_by']]?.name,
          addedFromFingerprint: await addingFingerprint(
            enrollment(raw)?['added_by'] as String?,
          ),
          lastSeenAt: profiles[raw['id']]?.lastSeenAt,
        ),
    ];
    AppLogger.instance.event(
      LogEvents.apiDeviceProfilesObserved,
      fields: {
        'stage': LogValue.token('rows'),
        'count': LogValue.count(rows.length),
        'cachedCount': LogValue.count(profiles.length),
        'freshCount': LogValue.count(
          rows.where((row) => row.presenceFresh).length,
        ),
        'unknownCount': LogValue.count(
          rows
              .where((row) => !row.presenceFresh || row.lastSeenAt == null)
              .length,
        ),
        if (_profileSnapshotAt case final snapshot?)
          'snapshotAgeMs': LogValue.elapsed(
            DateTime.now().difference(snapshot),
          ),
        'recentCount': LogValue.count(
          rows
              .where(
                (row) =>
                    row.presenceFresh &&
                    row.lastSeenAt != null &&
                    DateTime.now().difference(row.lastSeenAt!).abs() <=
                        const Duration(minutes: 2),
              )
              .length,
        ),
        'fallbackCount': LogValue.count(
          rows.where((row) => row.name == null).length,
        ),
      },
    );
    return rows;
  }

  @override
  Stream<void> get authorityChanges => Stream<void>.multi((sink) {
    final state = store.changes.listen(sink.add);
    final authority = keys.store.changes.listen(sink.add);
    sink.onCancel = () async {
      await state.cancel();
      await authority.cancel();
    };
  });

  @override
  Future<E2eAddAuthority> authority() async {
    await _reconcileTerminalIntent();
    return _authority(await store.readSnapshot());
  }

  /// Credential reads require signed administrator membership, not possession
  /// of the owner's private signing seed used for device-list mutations.
  Future<bool> isAdministrator() async {
    final state = await store.readSnapshot();
    final self = await keys.publicDevice();
    final list = protocolMap(state['list']);
    final body = protocolMap(list['body']);
    final owner = state['owner'] as String;
    if (state['mode'] != 'e2e_v1' ||
        body['binding'] != store.binding ||
        body['owner_key'] != owner ||
        state['listHash'] != hex(await sha256(canonical(list))) ||
        !await verifySignature(owner, [
          ...domain('device-list'),
          ...canonical({'body': body, 'signer': list['signer']}),
        ], list['signature'] as String)) {
      protocolFail('untrusted_signer');
    }
    return (body['devices'] as List).any(
      (device) =>
          device['admin'] == true &&
          canonicalString(device) == canonicalString(self),
    );
  }

  Future<void> _reconcileTerminalIntent() => store.transaction((s) async {
    final change = s['deviceChange'];
    final terminal = s['addCodeTerminal'];
    if (change == null || change['pairId'] == null || terminal == null) return;
    final t = protocolMap(terminal['body']);
    if (t['pair_id'] != change['pairId'] ||
        t['binding'] != store.binding ||
        t['predecessor_hash'] != change['previous'] ||
        t['predecessor_epoch'] != change['epoch']) {
      return;
    }
    await TrustedAddCode.verifyMessage(
      'terminal-receipt',
      protocolMap(terminal),
      s['list']['body']['connector']['sign_key'] as String,
    );
    final plans = (t['plans'] as List)
        .map((p) => p['plan_id'] as String)
        .toSet();
    if (change['planId'] != null && !plans.contains(change['planId'])) {
      protocolFail('revision_conflict');
    }
    // The signed terminal binds this exact pair and predecessor even when the
    // prepare response was lost. Newer/unrelated intents cannot match it.
    for (final id in plans) {
      await keys.cancelRotation(id, onlyIfMatching: true);
      await keys.retireAddCodeEvidence(id);
      if (s['normalProposal'] == id) s.remove('normalProposal');
    }
    s.remove('deviceChange');
    trustedAddEvent('membership_intent_retired', binding: store.binding);
  });

  Future<E2eAddAuthority> _authority(
    Map<String, dynamic> state, {
    String? pairId,
    bool committing = false,
  }) async {
    final list = protocolMap(state['list']), body = protocolMap(list['body']);
    final self = await keys.publicDevice();
    final owner = await keys.ownerPublicKey();
    final members = (body['devices'] as List).where(
      (d) => canonicalString(d) == canonicalString(self) && d['admin'] == true,
    );
    if (keys.readOnly ||
        owner == null ||
        owner != state['owner'] ||
        owner != body['owner_key'] ||
        members.length != 1 ||
        state['mode'] != 'e2e_v1' ||
        body['binding'] != store.binding ||
        state['listHash'] != hex(await sha256(canonical(list))) ||
        !await verifySignature(owner, [
          ...domain('device-list'),
          ...canonical({'body': body, 'signer': list['signer']}),
        ], list['signature'] as String)) {
      trustedAddEvent('authority_denied', binding: store.binding);
      return E2eAddAuthority.ownerRequired;
    }
    final change = state['deviceChange'];
    if (state['activeMembership'] != null ||
        state['deviceAdd']?['state'] == 'cancel_pending' ||
        (!committing && (change != null || state['deviceAdd'] != null)) ||
        (committing && change != null && change['pairId'] != pairId)) {
      trustedAddEvent('authority_busy', binding: store.binding);
      return E2eAddAuthority.busy;
    }
    return E2eAddAuthority.allowed;
  }

  Future<void> _requireAuthority(
    Map<String, dynamic> state, {
    String? pairId,
    bool committing = false,
  }) async {
    final result = await _authority(
      state,
      pairId: pairId,
      committing: committing,
    );
    if (result != E2eAddAuthority.allowed) {
      protocolFail(result == E2eAddAuthority.busy ? 'work_busy' : 'forbidden');
    }
  }

  Future<void> _checkCommitAuthority(
    String? pairId,
    String previous,
    String actionId,
  ) async {
    final state = await store.readSnapshot();
    await _requireAuthority(state, pairId: pairId, committing: true);
    if (state['listHash'] != previous ||
        state['deviceChange']?['actionId'] != actionId) {
      protocolFail('revision_conflict');
    }
  }

  Future<void> _commit(Map<String, dynamic> candidate, String planId) async {
    final watch = Stopwatch()..start();
    try {
      await commitAndReconnect({'plan_id': planId, 'list': candidate});
    } on Object catch (error) {
      trustedAddEvent(
        'membership_unknown',
        error: error,
        binding: store.binding,
        elapsed: watch.elapsed,
      );
      // A lost reply may race the foreground reader installing the signed
      // chain and authenticating the connector's first new-epoch envelope.
      // Opening the gateway also resumes this reconciliation after restart.
      final target = hex(await sha256(canonical(candidate)));
      Future<bool> confirmed() async {
        final state = await store.readSnapshot();
        return state['listHash'] == target &&
            state['membershipConfirmed'] == target;
      }

      if (!await confirmed()) await gateway();
      if (!await confirmed()) {
        rethrow;
      }
      trustedAddEvent(
        'membership_recovered',
        binding: store.binding,
        elapsed: watch.elapsed,
      );
    }
  }

  @override
  Future<bool> cancellationPending() async {
    final pending = (await store.readSnapshot())['deviceAdd'];
    if (pending != null &&
        (pending['state'] == 'requesting' ||
            pending['state'] == 'cancel_pending')) {
      // Refresh has no display consent. Resolve the exact old action by
      // cancellation rather than showing an invitation from an abandoned wait.
      await closeOffer();
    }
    return (await store.readSnapshot())['deviceAdd']?['state'] ==
        'cancel_pending';
  }

  @override
  Future<bool> closeOffer() => _trace('cancel', _closeOffer);

  Future<bool> _closeOffer() async {
    final pending = (await store.readSnapshot())['deviceAdd'];
    if (pending == null) {
      final receipts =
          (await store.readSnapshot())['offeredPairs'] as List? ?? [];
      return receipts.isNotEmpty && receipts.last['state'] == 'cancelled';
    }
    var pairId =
        pending['pairId'] ??
        pending['invitation']?['body']?['qr']?['pair_id'] ??
        pending['qr']?['pair_id'];
    final actionId = pending['actionId'];
    final previous =
        pending['headHash'] ?? pending['invitation']?['body']?['list_hash'];
    final epoch = pending['epoch'] ?? pending['invitation']?['body']?['epoch'];
    pending.remove('qr');
    pending.remove('invitation');
    // Strip both protected legacy copies before network work. Keep only the
    // public handle/pins until its authenticated receipt arrives.
    await sweepTrustedAddSecrets(store, startup: true);
    final actor = await gateway();
    if (pairId == null) {
      // The offline call may never have reached the connector. Reuse its
      // idempotency key to reserve/discover the cancellation handle first.
      // The cancel_pending fence prevents retaining or displaying its secret.
      try {
        await actor.pairOffer(actionId as String);
      } on HermesE2eRemoteRefusal catch (error) {
        if (!{'pair_expired', 'pair_used'}.contains(error.connectorCode)) {
          rethrow;
        }
        trustedAddEvent(
          'cancel_offer_terminal',
          error: error,
          binding: store.binding,
        );
      }
      pairId = (await store.readSnapshot())['deviceAdd']?['pairId'];
    }
    final receipt = await actor.request('membership_cancel', {
      'plan_id': actionId,
      'clientActionId': actionId,
    });
    if (receipt['plan_id'] != actionId ||
        receipt['clientActionId'] != actionId ||
        receipt['previous'] != previous ||
        epoch is! int ||
        receipt['next_epoch'] != epoch + 1 ||
        receipt['added'] != null ||
        receipt['candidate_hash'] != null ||
        canonicalString(receipt['remove']) != '[]' ||
        canonicalString(receipt['proposals']) != '[]') {
      protocolFail('revision_conflict');
    }
    await store.transaction((s) async {
      final receipts = List<dynamic>.from(s['offeredPairs'] as List? ?? []);
      final matches = receipts.where((r) => r['actionId'] == actionId);
      if (matches.isEmpty) {
        receipts.add({
          'id': pairId,
          'actionId': actionId,
          'state': 'cancelled',
        });
      } else {
        for (final row in matches) {
          row['state'] = 'cancelled';
        }
      }
      s['offeredPairs'] = receipts;
      if (s['deviceAdd']?['actionId'] == actionId) s.remove('deviceAdd');
      if (pairId != null && s['deviceChange']?['pairId'] == pairId) {
        s.remove('deviceChange');
      }
    });
    trustedAddEvent(
      'cancelled',
      invitationId: pairId as String?,
      binding: store.binding,
    );
    return true;
  }

  Future<T> _trace<T>(String operation, Future<T> Function() action) async {
    final watch = Stopwatch()..start();
    trustedAddEvent('${operation}_started', binding: store.binding);
    try {
      final value = await action();
      if (value == false ||
          value == E2eDeviceChange.pending ||
          value == E2eDeviceChange.unknown) {
        trustedAddEvent(
          '${operation}_pending',
          error: StateError('Invitation result unconfirmed'),
          elapsed: watch.elapsed,
          binding: store.binding,
        );
      } else {
        trustedAddEvent(
          '${operation}_ok',
          elapsed: watch.elapsed,
          binding: store.binding,
        );
      }
      return value;
    } on Object catch (error) {
      trustedAddEvent(
        '${operation}_unknown',
        error: error,
        elapsed: watch.elapsed,
        binding: store.binding,
      );
      rethrow;
    }
  }

  /// A reconnect may finish an abandoned display, never a live display wait.
  Future<void> reconcileAbandonedOffer() async {
    if ((await store.readSnapshot())['deviceAdd']?['state'] ==
        'cancel_pending') {
      await closeOffer();
    }
  }

  @override
  Future<E2eDeviceChange> revoke(String endpoint) => _trace('revoke', () async {
    var active = true;
    final watch = Stopwatch()..start();
    Future<void> current() async {
      store.requireCurrent();
      if (!active || watch.elapsed >= revokeDeadline) {
        throw TimeoutException('Membership outcome unconfirmed');
      }
    }

    final work = () async {
      var conflicts = 0;
      while (true) {
        await current();
        await _retireSupersededRevoke();
        try {
          await _cancelConflictingAdd(endpoint, current);
          await _replanExpandedRevoke(current);
          final result = await _change(endpoint, authorize: current);
          if (result == E2eDeviceChange.applied) return result;
          trustedAddEvent('revoke_waiting', binding: store.binding);
        } on Object catch (error) {
          var superseded = false;
          final change = (await store.readSnapshot())['deviceChange'];
          if (change?['candidate'] != null) {
            // Reconnect can fail before its shorter deadline too. A durable
            // candidate may already be published: observe proof without
            // republishing it or turning a failed reader into a failed revoke.
            final target = hex(await sha256(canonical(change['candidate'])));
            trustedAddEvent(
              'revoke_confirming',
              error: error,
              binding: store.binding,
              elapsed: watch.elapsed,
            );
            while (true) {
              await current();
              try {
                await gateway();
              } on Object catch (recoveryError) {
                AppLogger.instance.event(
                  recoveryError is TimeoutException
                      ? LogEvents.apiHermesConnectTimedOut
                      : LogEvents.apiHermesConnectDegraded,
                  fields: {
                    'stage': LogValue.token('membership_reconcile'),
                    'state': LogValue.token('membership_observation_unknown'),
                    'gateway': LogValue.ref(LogRef.gateway(store.binding)),
                    'elapsedMs': LogValue.elapsed(watch.elapsed),
                    'reason': LogValue.token(e2eFailureReason(recoveryError)),
                    'errorRuntimeType': LogValue.errorType(recoveryError),
                    'errorCode': LogValue.errorCode(
                      recoveryError is LoggableError
                          ? recoveryError.errorCode
                          : AppErrorCode.asyncReadFailed,
                    ),
                    if (recoveryError is HermesE2eRemoteRefusal)
                      ...recoveryError.fields,
                  },
                );
              }
              final settled = await store.readSnapshot();
              if (settled['membershipConfirmed'] == settled['listHash'] &&
                  !(settled['list']['body']['devices'] as List).any(
                    (device) => device['id'] == endpoint,
                  )) {
                return E2eDeviceChange.applied;
              }
              if (settled['listHash'] != change['previous'] &&
                  settled['listHash'] != target) {
                // Only a verified competing head permits replacing the exact
                // candidate. The next iteration retires its stale local plan.
                superseded = true;
                break;
              }
              await Future<void>.delayed(const Duration(milliseconds: 250));
            }
          }
          final retryable =
              superseded ||
              (error is HermesE2eRemoteRefusal
                  ? const {
                      'revision_conflict',
                      'stale_epoch',
                    }.contains(error.connectorCode)
                  : error is FormatException &&
                        const {
                          'revision_conflict',
                          'stale_epoch',
                          'work_busy',
                        }.contains(error.message));
          if (!retryable || ++conflicts >= 3) rethrow;
          AppLogger.instance.event(
            LogEvents.apiHermesConnectDegraded,
            fields: {
              'stage': LogValue.token('membership_replan'),
              'gateway': LogValue.ref(LogRef.gateway(store.binding)),
              'state': LogValue.token('revoke_retry'),
              'reason': LogValue.token('revision_conflict'),
              'count': LogValue.count(conflicts),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                error is LoggableError
                    ? error.errorCode
                    : AppErrorCode.asyncReadFailed,
              ),
              if (error is HermesE2eRemoteRefusal) ...error.fields,
            },
          );
          // Another local owner may still be collecting survivor proposals.
          // Wait for its confirmed head instead of replacing its intent.
          final state = await store.readSnapshot();
          final pending = state['deviceChange'];
          if (pending != null && pending['endpoint'] != endpoint) {
            final action = pending['actionId'];
            for (var wait = 0; wait < 40; wait++) {
              await current();
              final next = await store.readSnapshot();
              if (next['listHash'] != state['listHash'] ||
                  next['deviceChange']?['actionId'] != action) {
                break;
              }
              await Future<void>.delayed(const Duration(milliseconds: 250));
            }
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }();
    try {
      return await bounded(
        work,
        within: revokeDeadline,
        onTimeout: LogEvents.apiHermesConnectTimedOut,
        fields: {
          'stage': LogValue.token('membership_revoke'),
          'gateway': LogValue.ref(LogRef.gateway(store.binding)),
        },
      );
    } on TimeoutException catch (error) {
      await _logSilentSurvivors(error);
      rethrow;
    } finally {
      // A timeout does not cancel a future. Fence every subsequent signing and
      // commit boundary; an already published candidate remains reconcilable.
      active = false;
    }
  });

  Future<void> _replanExpandedRevoke(Future<void> Function() current) async {
    final state = await store.readSnapshot();
    final change = state['deviceChange'];
    if (change == null ||
        change['pairId'] != null ||
        change['candidate'] != null ||
        change['planId'] == null ||
        canonicalString(change['remove']) ==
            canonicalString(change['plannedRemove'])) {
      return;
    }
    await _requireAuthority(state, committing: true);
    await current();
    final receipt = await (await gateway()).request('membership_cancel', {
      'plan_id': change['planId'],
      'clientActionId': change['actionId'],
    });
    if (receipt['plan_id'] != change['planId'] ||
        receipt['clientActionId'] != change['actionId'] ||
        receipt['previous'] != change['previous'] ||
        receipt['next_epoch'] != (change['epoch'] as int) + 1 ||
        receipt['candidate_hash'] != null ||
        canonicalString(receipt['remove']) !=
            canonicalString(change['plannedRemove'])) {
      protocolFail('revision_conflict');
    }
    await store.transaction((s) async {
      await keys.cancelRotation(
        change['planId'] as String,
        onlyIfMatching: true,
      );
      if (s['normalProposal'] == change['planId']) s.remove('normalProposal');
      final pending = s['deviceChange'];
      if (s['listHash'] == change['previous'] &&
          (pending == null || pending['actionId'] == change['actionId'])) {
        // Each target was reserved by a verified owner revoke call. Combining
        // those intents lets both offline targets leave the survivor set;
        // no unrequested endpoint is removed to make a rotation progress.
        s['deviceChange'] = {
          'endpoint': change['endpoint'],
          'pairId': null,
          'actionId': hex(randomBytes(16)),
          'epoch': s['list']['body']['epoch'],
          'previous': s['listHash'],
          'remove': pending?['remove'] ?? change['remove'],
        };
      }
    });
    trustedAddEvent('revoke_replanned', binding: store.binding);
  }

  Future<void> _cancelConflictingAdd(
    String endpoint,
    Future<void> Function() current,
  ) async {
    final state = await store.readSnapshot();
    final change = state['deviceChange'];
    if (change == null || change['pairId'] == null) {
      return;
    }
    if (!(state['list']['body']['devices'] as List).any(
      (device) => device['id'] == endpoint,
    )) {
      return;
    }
    if ((await keys.publicDevice())['id'] == endpoint) {
      protocolFail('forbidden');
    }
    await _requireAuthority(
      state,
      pairId: change['pairId'] as String,
      committing: true,
    );
    await current();
    final actor = await gateway();
    final receipt = await actor.request('membership_cancel', {
      'plan_id': change['planId'] ?? change['actionId'],
      'clientActionId': change['actionId'],
    });
    if (receipt['clientActionId'] != change['actionId'] ||
        change['planId'] != null && receipt['plan_id'] != change['planId'] ||
        receipt['previous'] != change['previous'] ||
        receipt['next_epoch'] != (change['epoch'] as int) + 1 ||
        receipt['candidate_hash'] != null ||
        canonicalString(receipt['remove']) != '[]') {
      protocolFail('revision_conflict');
    }
    await store.transaction((s) async {
      await keys.cancelRotation(
        receipt['plan_id'] as String,
        onlyIfMatching: true,
      );
      if (s['normalProposal'] == receipt['plan_id']) s.remove('normalProposal');
      if (s['deviceChange']?['actionId'] == change['actionId']) {
        s.remove('deviceChange');
      }
    });
    trustedAddEvent('revoke_add_cancelled', binding: store.binding);
  }

  Future<void> _retireSupersededRevoke() => store.transaction((state) async {
    final change = state['deviceChange'];
    if (change == null ||
        change['pairId'] != null ||
        change['previous'] == state['listHash']) {
      return;
    }
    // Pinning precedes activation. Our committed candidate still needs its
    // staged private key and intent until a new-epoch envelope confirms it.
    if (change['candidate'] != null &&
        hex(await sha256(canonical(change['candidate']))) ==
            state['listHash']) {
      return;
    }
    // A verified successor makes an old-revision plan unable to commit. Never
    // infer success from this cleanup; the caller still checks confirmation.
    final plan = change['planId'];
    if (plan is String) {
      await keys.cancelRotation(plan, onlyIfMatching: true);
      if (state['normalProposal'] == plan) state.remove('normalProposal');
    }
    state.remove('deviceChange');
    trustedAddEvent('revoke_replanned', binding: store.binding);
  });

  /// Revision-6 continuation reuses survivor rotation, with a fresh authority
  /// check at every signing/commit boundary and exact confirmed joiner scope.
  Future<E2eDeviceChange> addCode(
    String pairId,
    Map<String, dynamic> device,
    Future<void> Function() authorize,
  ) async {
    try {
      return await _change(
        null,
        pairId: pairId,
        confirmedDevice: device,
        authorize: authorize,
      );
    } on Object catch (error) {
      if (error is TimeoutException ||
          error is FormatException && error.message == 'pair_expired') {
        await _logSilentSurvivors(error);
      }
      // The add-code operation owns the user-visible failure and its log.
      rethrow;
    }
  }

  Future<void> _logSilentSurvivors(Object error) async {
    final change = (await store.readSnapshot())['deviceChange'];
    for (final endpoint in change?['missingProposals'] as List? ?? []) {
      final lastSeen = _profiles[endpoint]?.lastSeenAt;
      AppLogger.instance.event(
        LogEvents.apiHermesConnectTimedOut,
        fields: {
          'stage': LogValue.token('membership_proposals'),
          'state': LogValue.token('survivor_silent'),
          'gateway': LogValue.ref(LogRef.gateway(store.binding)),
          'endpoint': LogValue.ref(LogRef.opaque(endpoint as String)),
          if (lastSeen != null)
            'lastSeenAt': LogValue.number(lastSeen.millisecondsSinceEpoch),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.providerTimeout),
        },
      );
    }
  }

  Future<E2eDeviceChange> _change(
    String? endpoint, {
    String? pairId,
    Map<String, dynamic>? confirmedDevice,
    Future<void> Function()? authorize,
  }) async {
    await authorize?.call();
    if (endpoint != null) requireHex(endpoint, 16);
    var state = await store.readSnapshot();
    final list = protocolMap(state['list']), body = protocolMap(list['body']);
    final self = await keys.publicDevice();
    final owner = await keys.ownerPublicKey();
    if (owner == null ||
        owner != body['owner_key'] ||
        !(body['devices'] as List).any(
          (d) => d['id'] == self['id'] && d['admin'] == true,
        ) ||
        endpoint == self['id']) {
      protocolFail('forbidden');
    }
    if (endpoint != null &&
        !(body['devices'] as List).any((d) => d['id'] == endpoint)) {
      return state['membershipConfirmed'] == state['listHash']
          ? E2eDeviceChange.applied
          : E2eDeviceChange.pending;
    }
    if (endpoint != null) await _requireAuthority(state, committing: true);
    final reservation = await store.transaction((s) async {
      if (s['listHash'] != state['listHash']) protocolFail('revision_conflict');
      final existing = s['deviceChange'];
      if (existing != null && existing['pairId'] == null) {
        existing['remove'] ??= [existing['endpoint']];
      }
      var expanded = false;
      if (existing != null &&
          (existing['endpoint'] != endpoint || existing['pairId'] != pairId)) {
        if (pairId != null || existing['pairId'] != null) {
          protocolFail('work_busy');
        }
        final remove = List<String>.from(
          existing['remove'] as List? ?? [existing['endpoint']],
        );
        if (!remove.contains(endpoint)) {
          remove.add(endpoint!);
          remove.sort();
          existing['remove'] = remove;
          expanded = true;
        }
      }
      final automatic = s['addAuto'];
      final approval = automatic?['approval']?['body'];
      final approvalAction =
          addAutoEnabled &&
              pairId != null &&
              automatic?['owner'] == true &&
              automatic?['pairId'] == pairId &&
              automatic?['approvalAcknowledged'] == true &&
              automatic?['intent'] == automatic?['generation'] &&
              automatic?['fence'] == null &&
              automatic?['creationDisabled'] != true &&
              approval?['group_id'] == automatic?['group'] &&
              approval?['pair_id'] == pairId &&
              approval?['predecessor_hash'] == s['listHash'] &&
              approval?['predecessor_epoch'] == body['epoch'] &&
              canonicalString(approval?['device']) ==
                  canonicalString(confirmedDevice)
          ? automatic?['appIds']?['trusted_add_auto_approve'] as String?
          : null;
      if (existing == null && approvalAction != null) {
        requireHex(approvalAction, 16);
        AppLogger.instance.event(
          LogEvents.apiHermesPathObserved,
          fields: {
            'stage': LogValue.token('membership_prepare'),
            'state': LogValue.token('approval_action_reused'),
          },
        );
      }
      // Approval already prepared this exact action remotely. Adopt its durable
      // ID before requesting/reusing the plan; a fresh ID would miscorrelate it.
      // Reserve and read atomically so concurrent managers retain the same CAS.
      final change = s['deviceChange'] ??= {
        'endpoint': endpoint,
        'pairId': pairId,
        'actionId': approvalAction ?? hex(randomBytes(16)),
        'epoch': body['epoch'],
        'previous': s['listHash'],
        'remove': [?endpoint],
      };
      return <String, dynamic>{'change': change, 'expanded': expanded};
    });
    // Persist the new authorized target before reporting the local CAS conflict.
    // The existing operation can then cancel/re-plan instead of waiting for a
    // key proposal from a device the owner is concurrently removing.
    if (reservation['expanded'] == true) protocolFail('revision_conflict');
    final pending = protocolMap(reservation['change']);
    final removals = List<String>.from(
      pending['remove'] as List? ?? [?endpoint],
    );
    final actionId = pending['actionId'] as String;
    if (pending['candidate'] != null) {
      if (confirmedDevice != null &&
          !(pending['candidate']['body']['devices'] as List).any(
            (d) => canonicalString(d) == canonicalString(confirmedDevice),
          )) {
        protocolFail('scope_mismatch');
      }
      await authorize?.call();
      await _checkCommitAuthority(
        pairId,
        pending['previous'] as String,
        actionId,
      );
      await _commit(
        protocolMap(pending['candidate']),
        pending['planId'] as String,
      );
      final settled = await store.readSnapshot();
      if (pairId != null &&
          settled['membershipConfirmed'] == settled['listHash']) {
        await sweepTrustedAddSecrets(store, committed: true);
      }
      final absent =
          pairId != null ||
          !(settled['list']['body']['devices'] as List).any(
            (d) => d['id'] == endpoint,
          );
      return absent && settled['membershipConfirmed'] == settled['listHash']
          ? E2eDeviceChange.applied
          : E2eDeviceChange.pending;
    }
    final actor = await gateway();
    if ((await store.readSnapshot())['listHash'] != state['listHash']) {
      protocolFail('revision_conflict');
    }
    await authorize?.call();
    final plan = await actor.request('membership_prepare', {
      'clientActionId': actionId,
      'expectedEpoch': body['epoch'],
      'remove': removals,
      'pair_id': pairId,
    });
    if (plan['clientActionId'] != actionId ||
        plan['previous'] != state['listHash'] ||
        plan['next_epoch'] != (body['epoch'] as int) + 1 ||
        (pairId == null ? plan['added'] != null : plan['added'] == null) ||
        canonicalString(plan['remove']) != canonicalString(removals)) {
      protocolFail('revision_conflict');
    }
    if (confirmedDevice != null &&
        canonicalString(plan['added']) != canonicalString(confirmedDevice)) {
      protocolFail('scope_mismatch');
    }
    requireHex(plan['plan_id'], 16);
    final expanded = await store.transaction((s) async {
      if (s['deviceChange']?['actionId'] != actionId ||
          s['listHash'] != plan['previous']) {
        protocolFail('revision_conflict');
      }
      s['deviceChange']['planId'] = plan['plan_id'];
      s['deviceChange']['plannedRemove'] = plan['remove'];
      return pairId == null &&
          canonicalString(s['deviceChange']['remove']) !=
              canonicalString(plan['remove']);
    });
    if (expanded) protocolFail('revision_conflict');
    await saveAddCodeSurvivorPlan(store, plan);
    if (!await saveAddAutoSurvivorPlan(store, plan, enabled: addAutoEnabled)) {
      return E2eDeviceChange.pending;
    }
    await authorize?.call();
    final proposal = await store.transaction((s) async {
      if (s['listHash'] != plan['previous']) protocolFail('revision_conflict');
      if (!requireAddAutoStaging(
        store,
        s,
        plan['plan_id'] as String,
        enabled: addAutoEnabled,
      )) {
        protocolFail('intent_invalidated');
      }
      return keys.proposeRotation(
        plan['plan_id'] as String,
        plan['next_epoch'] as int,
        plan['previous'] as String,
        retainAddCodeEvidence:
            plan['plan_binding'] != null ||
            s['r7Survivors']?[plan['plan_id']] != null,
        requireLive: () {
          if (!requireAddAutoStaging(
            store,
            s,
            plan['plan_id'] as String,
            enabled: addAutoEnabled,
          )) {
            protocolFail('intent_invalidated');
          }
        },
      );
    });
    await store.transaction((s) async {
      if (!requireAddAutoStaging(
        store,
        s,
        plan['plan_id'] as String,
        enabled: addAutoEnabled,
      )) {
        protocolFail('intent_invalidated');
      }
      final row = s['r7Survivors']?[plan['plan_id']];
      if (row != null) row['proposal'] = proposal;
    });
    final ready = await actor.request('key_proposal', {
      'plan_id': plan['plan_id'],
      'proposal': proposal,
    });
    if (ready['plan_id'] != plan['plan_id'] ||
        ready['previous'] != plan['previous'] ||
        ready['next_epoch'] != plan['next_epoch'] ||
        canonicalString(ready['added']) != canonicalString(plan['added']) ||
        canonicalString(ready['remove']) != canonicalString(plan['remove'])) {
      protocolFail('revision_conflict');
    }
    final survivors = [
      body['connector'],
      ...body['devices'] as List,
    ].where((d) => !removals.contains(d['id'])).map(protocolMap).toList();
    final proposals = (ready['proposals'] as List).map(protocolMap).toList();
    final missing = survivors
        .where(
          (member) =>
              !proposals.any((p) => p['body']['endpoint_id'] == member['id']),
        )
        .map((member) => member['id'] as String)
        .toList();
    await store.transaction((s) async {
      if (s['deviceChange']?['actionId'] == actionId) {
        s['deviceChange']['missingProposals'] = missing;
      }
    });
    if (proposals.length != survivors.length) {
      for (final endpoint in missing) {
        final lastSeen = _profiles[endpoint]?.lastSeenAt;
        AppLogger.instance.event(
          LogEvents.apiHermesPathObserved,
          fields: {
            'stage': LogValue.token('membership_proposals'),
            'state': LogValue.token('survivor_waiting'),
            'gateway': LogValue.ref(LogRef.gateway(store.binding)),
            'planId': LogValue.ref(LogRef.opaque(plan['plan_id'] as String)),
            'endpoint': LogValue.ref(LogRef.opaque(endpoint)),
            'lastSeenKnown': LogValue.flag(lastSeen != null),
            if (lastSeen != null)
              'lastSeenAt': LogValue.number(lastSeen.millisecondsSinceEpoch),
          },
        );
      }
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('membership_proposals'),
          'state': LogValue.token('waiting'),
          'count': LogValue.count(proposals.length),
          'expectedCount': LogValue.count(survivors.length),
        },
      );
      return E2eDeviceChange.pending;
    }
    final rotated = <Map<String, dynamic>>[];
    for (final member in survivors) {
      final matches = proposals.where(
        (p) => p['body']['endpoint_id'] == member['id'],
      );
      if (matches.length != 1) {
        protocolFail('revision_conflict');
      }
      final q = matches.single, b = protocolMap(q['body']);
      exact(q, ['body', 'signature']);
      exact(b, [
        'plan_id',
        'binding',
        'next_epoch',
        'previous',
        'endpoint_id',
        'key_id',
        'enc_key',
      ]);
      if (b['plan_id'] != plan['plan_id'] ||
          b['binding'] != store.binding ||
          b['next_epoch'] != plan['next_epoch'] ||
          b['previous'] != plan['previous'] ||
          !await verifySignature(member['sign_key'] as String, [
            ...domain('key-proposal'),
            ...canonical(b),
          ], q['signature'] as String)) {
        protocolFail('invalid_signature');
      }
      rotated.add({...member, 'key_id': b['key_id'], 'enc_key': b['enc_key']});
    }
    final devices = [
      ...rotated.skip(1),
      if (plan['added'] != null) protocolMap(plan['added']),
    ]..sort((a, b) => (a['id'] as String).compareTo(b['id'] as String));
    final unsigned = <String, dynamic>{
      'body': {
        ...body,
        'epoch': plan['next_epoch'],
        'previous': plan['previous'],
        'connector': rotated.first,
        'devices': devices,
      },
      'signer': 'owner',
    };
    await _checkCommitAuthority(pairId, state['listHash'] as String, actionId);
    await authorize?.call();
    final candidate = {
      ...unsigned,
      'signature': hex(
        (await keys.sign([
          ...domain('device-list'),
          ...canonical(unsigned),
        ], owner: true)).bytes,
      ),
    };
    await verifyDeviceList(candidate, owner, list);
    await store.transaction((s) async {
      if (s['listHash'] != state['listHash'] ||
          s['deviceChange']?['actionId'] != actionId ||
          pairId == null &&
              canonicalString(s['deviceChange']['remove']) !=
                  canonicalString(plan['remove'])) {
        protocolFail('revision_conflict');
      }
      s['deviceChange'] = {
        ...protocolMap(s['deviceChange']),
        'planId': plan['plan_id'],
        'candidate': candidate,
      };
    });
    await _checkCommitAuthority(pairId, state['listHash'] as String, actionId);
    await authorize?.call();
    await _commit(candidate, plan['plan_id'] as String);
    state = await store.readSnapshot();
    if (pairId != null &&
        state['membershipConfirmed'] ==
            hex(await sha256(canonical(candidate)))) {
      await sweepTrustedAddSecrets(store, committed: true);
    }
    return state['membershipConfirmed'] ==
            hex(await sha256(canonical(candidate)))
        ? E2eDeviceChange.applied
        : E2eDeviceChange.pending;
  }
}

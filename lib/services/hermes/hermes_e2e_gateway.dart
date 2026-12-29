// SPDX-License-Identifier: MIT
import 'dart:async';
import '../e2e/device_profiles.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../logging/app_logger.dart';
import '../logging/log_fields.dart';
import '../e2e/protocol/protocol.dart';
import '../logging/log_events.dart';
import 'hermes_e2e_mailbox.dart';
import 'hermes_relay_client.dart' show boundHermesRelayTransportRetryAfter;
import 'hermes_e2e_device_port.dart';
import 'hermes_agent_credentials_wire.dart';
import 'hermes_agent_credentials_client.dart'
    show requireAgentCredentialsAdmission;
import 'hermes_e2e_transport.dart';
import 'hermes_e2e_offer.dart';
import 'hermes_add_code_wire.dart';
import '../e2e/add_code_diagnostics.dart';
import '../e2e/add_code_refresh.dart';
import '../e2e/trusted_add_auto_wire.dart';
import '../e2e/trusted_add_auto_survivor.dart';
import '../e2e/trusted_add_auto_diagnostics.dart';
import '../e2e/protocol/trusted_add_auto_adapter.dart';

part 'hermes_e2e_gateway_add_code.dart';
part 'hermes_e2e_gateway_add_auto.dart';
part 'hermes_e2e_gateway_request.dart';
part 'hermes_e2e_gateway_refusal.dart';

/// The repository's disposition of a signed reply at its durable boundary.
enum HermesE2eReplyDisposition {
  committed,
  obsolete,
  mismatch,

  /// An earlier pass already committed the reply's effect.
  settled,
}

/// Foreground mailbox actor. Poll, requests and blob transfers share one reader.
final class HermesE2eGateway
    implements HermesE2eDevicePort, HermesE2eDeviceProfilesPort {
  HermesE2eGateway({
    required this.transport,
    required this.mailbox,
    required this.apply,
    this.applyStreamBatch,
    this.commitDurableReply,
    this.oldEpochConnect = HermesE2eMailbox.connect,
    required this.requireCurrent,
    this.onClosing,
  }) {
    _codeFrames = AddCodeDelivery.socketFrames(
      transport.protocol.store.binding,
      transport.protocol.endpoint,
    ).listen(_codeFrameAvailable);
  }
  final HermesE2eTransport transport;
  final HermesMailboxSession mailbox;
  final HermesMailboxConnector oldEpochConnect;
  bool _oldEpochReleaseBusy = false;
  bool membershipLeaveSupported = false;
  bool addCodeOwnerPassSupported = false;
  bool membershipLeavesChecked = false;
  late final deviceProfiles = DeviceProfilesClient(request: request);
  @override
  Future<List<DeviceProfile>> loadDeviceProfiles() => deviceProfiles.load();
  final Future<String?> Function(Map<String, dynamic>) apply;
  final Future<HermesE2eReplyDisposition> Function(
    Map<String, dynamic> state,
    Map<String, dynamic> owner,
    Map<String, dynamic> reply,
  )?
  commitDurableReply;

  static final _mediaResultOwner = Object();

  /// Carries the existing transfer fence through media intent and status RPCs.
  Future<T> withMediaResultOwner<T>(
    Map<String, Object?> owner,
    Future<T> Function() work,
  ) => runZoned(work, zoneValues: {_mediaResultOwner: owner});

  /// Optional stream application using the supplied transaction. Only ephemeral
  /// projections and mutations of that state are allowed; no nested store I/O.
  final Future<void> Function(List<Map<String, dynamic>>, Map<String, dynamic>)?
  applyStreamBatch;

  bool isRequestActive(String? id) =>
      id != null && (id == _requestId || id == _offerRequest);
  final void Function() requireCurrent;

  /// Retires in-memory session evidence before asynchronous teardown starts.
  final void Function()? onClosing;
  Future<void> _tail = Future.value();
  bool _closed = false;
  int _erasedThrough = 0;
  int _erasedEpoch = 0;
  ({int epoch, int through})? _deferredErase;
  bool _mailboxHasMore = false;
  bool _catchingUp = false;
  String? _offerRequest;
  String? _requestId;
  final _expiredRequests = <String>{};
  final _activeHistoryRequests = <String>{};
  final _activeCredentialRequests = <String>{};
  Map<String, dynamic>? _offer;
  bool _codeOffer = false;
  final _addCodePlans = <String, Map<String, dynamic>>{};
  final _deferredAutoNotices = <Map<String, dynamic>>[];
  StreamSubscription<String>? _codeFrames;
  final _pendingCodeFrames = <String>{};
  final _consumedCodeFrames = <String>{};
  bool _codeDrainQueued = false;
  Completer<void> _codeFrameWake = Completer<void>();

  Future<({String head, String plan})?>? _membershipPollYield;
  String? _yieldedMembershipPlan;
  bool _preparedCodeNoticeNeedsFetch = false;
  bool _addCodeCatchUpAnnounced = false;
  String? _addCodeEvidencePair;

  void _checkCurrent() {
    try {
      requireCurrent();
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiHermesConnectDegraded,
        fields: {
          'stage': LogValue.token('gateway_owner'),
          'gateway': LogValue.ref(
            LogRef.gateway(transport.protocol.store.binding),
          ),
          'reason': LogValue.token(
            error is AsyncOperationCancelledException
                ? error.reason
                : 'ownership_revoked',
          ),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            error is AsyncOperationCancelledException
                ? error.errorCode
                : AppErrorCode.providerAuthenticationFailed,
          ),
        },
      );
      rethrow;
    }
  }

  Future<T> _serial<T>(Future<T> Function() action) {
    final result = _tail.then((_) async {
      try {
        _checkCurrent();
        if (_closed) protocolFail('mailbox_unavailable');
        return await action();
      } on TimeoutException catch (error) {
        // Only a joined application wait can keep the reader. Unidentified
        // batch/stored deadlines must invalidate every raw exchange owner.
        if (error is! HermesE2eRequestTimeout || !error.gatewayIsHealthy) {
          _closed = true;
          await mailbox.close();
        }
        rethrow;
      } on AgentCredentialsException catch (error) {
        // A service permission refusal leaves authenticated chat/protocol
        // traffic usable. Add-code members intentionally are not admins.
        if (error.failure == AgentCredentialsFailure.forbidden) {
          _closed = true;
          await mailbox.close();
          rethrow;
        }
        rethrow;
      } on HermesE2eRemoteRefusal catch (error) {
        // A valid application refusal does not corrupt the mailbox reader.
        if (!error.isDeterministic) {
          _closed = true;
          await mailbox.close();
        }
        rethrow;
      } on HermesE2eRequestConflict catch (error) {
        if (error.mailbox && !error.retained) {
          final request = await transport.retireRefusedPublication();
          // A duplicate attempt can still be in flight. Retire this reader so
          // its late refusal cannot reach the next, unrelated request.
          _closed = true;
          await mailbox.close();
          // A poll can surface an older send's refusal. Never fail another
          // active request for it; its owner reads the durable refusal later.
          if (request == null || request != error.requestId) {
            throw const FormatException('mailbox_unavailable');
          }
        }
        rethrow;
      } on HermesBlobRateLimited {
        // A refused HTTPS piece never touched this reader's socket framing.
        rethrow;
      } on Object {
        _closed = true;
        await mailbox.close();
        rethrow;
      }
    });
    _tail = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.apiHermesConnectTimedOut
              : LogEvents.apiHermesConnectDegraded,
          fields: {
            'stage': LogValue.token('gateway_serial'),
            'gateway': LogValue.ref(
              LogRef.gateway(transport.protocol.store.binding),
            ),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : AppErrorCode.asyncReadFailed,
            ),
            if (error is LoggableError) ...error.fields,
            'reason': LogValue.token(
              error is AsyncOperationCancelledException
                  ? error.reason
                  : e2eFailureReason(error),
            ),
          },
        );
      },
    );
    return result;
  }

  /// Capture the refusal observer when this poll sends its fetch, after any
  /// pending scope updates have been applied by the reader.
  Future<void> poll({
    int batchLimit = 32,
    void Function() Function()? captureUnauthenticated,
  }) => _serial(() async {
    if (batchLimit < 1 || batchLimit > 32) throw ArgumentError('batchLimit');
    final pending = _membershipPollYield;
    _membershipPollYield = null;
    final continuation = await pending;
    if (continuation != null) {
      _yieldedMembershipPlan = continuation.plan;
      final state = await transport.protocol.store.readSnapshot();
      final op = state['addAuto'];
      if (state['listHash'] == continuation.head &&
          op?['fence'] == null &&
          op?['creationDisabled'] != true &&
          op?['start']?['body']?['plan_id'] == continuation.plan) {
        // A complete authenticated proposal reply already woke its foreground
        // owner. One idle fetch here would make commit join that network read.
        // Yield once; failed/abandoned continuations cannot suppress recovery.
        AppLogger.instance.event(
          LogEvents.apiHermesPathObserved,
          fields: {
            'stage': LogValue.token('poll'),
            'state': LogValue.token('foreground_continuation'),
            'count': LogValue.count(1),
          },
        );
        return;
      }
    }
    await _poll(
      batchLimit: batchLimit,
      captureUnauthenticated: captureUnauthenticated,
    );
  });

  Future<void> _prioritizeMembershipContinuation(
    Map<String, dynamic> plan,
  ) async {
    if (!transport.protocol.addAutoEnabled ||
        plan['plan_id'] == _yieldedMembershipPlan) {
      return;
    }
    // Publish ownership before the store await: an already queued idle poll
    // must join validation, rather than start a fetch ahead of exact commit.
    final pending = _membershipContinuation(plan);
    _membershipPollYield = pending;
    await pending;
  }

  Future<({String head, String plan})?> _membershipContinuation(
    Map<String, dynamic> plan,
  ) async {
    final state = await transport.protocol.store.readSnapshot();
    final op = state['addAuto'];
    if (op?['owner'] != true ||
        op?['approvalAcknowledged'] != true ||
        op?['fence'] != null ||
        op?['creationDisabled'] == true ||
        op?['intent'] != op?['generation'] ||
        op?['start']?['body']?['plan_id'] != plan['plan_id'] ||
        plan['previous'] != state['listHash'] ||
        plan['next_epoch'] != state['list']['body']['epoch'] + 1) {
      return null;
    }
    final expected = <Object?>{
      state['list']['body']['connector']['id'],
      for (final device in state['list']['body']['devices']) device['id'],
    }..removeAll(plan['remove'] as List);
    final proposals = plan['proposals'] as List;
    final actual = {
      for (final proposal in proposals) proposal['body']['endpoint_id'],
    };
    if (proposals.length != expected.length ||
        actual.length != expected.length ||
        !actual.containsAll(expected)) {
      return null;
    }
    return (head: state['listHash'] as String, plan: plan['plan_id'] as String);
  }

  Future<void> queueAddCodeApproval(Map<String, dynamic> approval) =>
      _serial(() async {
        // The owner chooses this path using authenticated peer evidence. A
        // replacement actor may not have replayed that notice yet. Approval is
        // the ordinary signed QR-add request; the connector prepares eagerly.
        final action = approval['body']['approval_action_id'] as String;
        await transport.enqueue('trusted_add_approve', {
          'clientActionId': action,
          'approval': approval,
        }, requestId: action);
        await transport.flush();
        addCodeEvent(AddCodeOperation.approval, 'queued', side: 'owner');
      });

  /// Keep the sole reader waiting before publication can retire this epoch.
  /// The notice is evidence for the owner verifier, never a transport ACK.
  Future<void> flushAddCodeCommit(String pair) => _serial(() async {
    final saved = (await transport.protocol.store.readSnapshot())['addAuto'];
    final group =
        saved?['owner'] == true &&
            saved?['pairId'] == pair &&
            saved?['approval'] != null
        ? saved['group'] as String?
        : null;
    final read = () async {
      for (var skipped = 0; skipped < 128; skipped++) {
        final frame = await _nextFrame();
        if (frame['type'] == 'add_code_notice') {
          final operation = await _codeNotice(frame);
          if (operation == 'terminal_result' && frame['pair_id'] == pair) {
            return;
          }
        } else if (frame['type'] == 'add_auto_notice') {
          await _autoNotice(frame);
          final op = (await transport.protocol.store.readSnapshot())['addAuto'];
          final evidence = op?['notices']?['evidence']?['body']?['body'];
          if (group != null &&
              frame['group_id'] == group &&
              op?['group'] == group &&
              canonicalString(evidence?['request']) ==
                  canonicalString(op?['evidenceRequest']?['body']) &&
              const {
                'committed',
                'noncommitted',
              }.contains(evidence?['state'])) {
            return;
          }
        } else if (frame['type'] == 'stored') {
          exact(frame, ['type', 'id', 'hash', 'expires']);
          requireHex(frame['id'], 16);
          requireHex(frame['hash'], 32);
          requireInteger(frame['expires']);
        } else if (frame['type'] == 'error') {
          _mailboxFailure(frame['code']);
        } else if (frame['type'] == 'publish_refused') {
          _mailboxFailure('idempotency_conflict');
        } else {
          protocolFail('invalid_shape');
        }
      }
      protocolFail('limit_exceeded');
    }();
    final work = Future.wait<void>([read, transport.flush()]);
    try {
      await bounded(
        work,
        within: InteractionBudgets.hermesRead,
        onTimeout: LogEvents.apiHermesConnectTimedOut,
      );
    } on Object {
      _closed = true;
      await mailbox.close();
      try {
        await work;
        // log-hygiene: ignore trustedAddEvent emits the typed error and stable code at this boundary.
      } on Object catch (error) {
        // This boundary joins the reader; _serial reports the original error.
        trustedAddEvent(
          'commit_receipt_reader_joined',
          error: error,
          binding: transport.protocol.store.binding,
        );
      }
      rethrow;
    }
  });

  Future<void> _poll({
    int batchLimit = 32,
    Future<void> Function()? afterApply,
    void Function() Function()? captureUnauthenticated,
  }) async {
    try {
      await _pollFrames(
        batchLimit: batchLimit,
        afterApply: afterApply,
        captureUnauthenticated: captureUnauthenticated,
      );
    } on Object {
      _closed = true;
      await mailbox.close();
      rethrow;
    }
  }

  Future<void> _pollFrames({
    required int batchLimit,
    Future<void> Function()? afterApply,
    void Function() Function()? captureUnauthenticated,
  }) async {
    if (batchLimit < 1 || batchLimit > 32) throw ArgumentError('batchLimit');
    final watch = Stopwatch()..start();
    _checkCurrent();
    if (_closed) {
      protocolFail('mailbox_unavailable');
    }
    await _drain();
    var more = true;
    // Yield after one bounded batch so opening a snapshot, Stop and queued
    // sends can make progress even with a reconnect backlog.
    for (var page = 0; page < 1 && more; page++) {
      final s = await transport.protocol.store.readSnapshot();
      final b = protocolMap(s['list']['body']);
      final sender = b['connector']['id'] as String;
      final onUnauthenticated = captureUnauthenticated?.call();
      mailbox.send({
        'type': 'fetch',
        'epoch': b['epoch'],
        'sender': sender,
        'after': s['streams']?[sender]?['through'] ?? 0,
        'limit': batchLimit,
      });
      final frame = await _nextReply(onUnauthenticated: onUnauthenticated);
      exact(frame, ['type', 'envelopes', 'more']);
      if (frame['type'] != 'batch' ||
          frame['envelopes'] is! List ||
          frame['more'] is! bool ||
          frame['envelopes'].length > 32) {
        protocolFail('invalid_shape');
      }
      final admissionWatch = Stopwatch()..start();
      await transport.receiveBatch([
        for (final envelope in frame['envelopes']) canonical(envelope),
      ]);
      _checkCurrent();
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('mailbox_admission'),
          'gateway': LogValue.ref(
            LogRef.gateway(transport.protocol.store.binding),
          ),
          'state': LogValue.token('ok'),
          'count': LogValue.count((frame['envelopes'] as List).length),
          'durationMs': LogValue.elapsed(admissionWatch.elapsed),
        },
      );
      // Admit the whole bounded batch before applying. An active result stays
      // in the inbox for its request owner; reapplying it per envelope makes a
      // streamed reply quadratic and starves Stop and queued sends.
      await _drain();
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('mailbox_batch'),
          'batchLimit': LogValue.count(batchLimit),
          'durationMs': LogValue.elapsed(watch.elapsed),
          'state': LogValue.token('applied'),
          'count': LogValue.count((frame['envelopes'] as List).length),
          'more': LogValue.flag(frame['more'] as bool),
        },
      );
      more = frame['more'] as bool;
      _mailboxHasMore = more;
    }
    await afterApply?.call();
    await _eraseDelivered();
    await transport.acknowledgeDelivery(
      flushOutbox: false,
      force: _catchingUp && !more,
    );
    _catchingUp = more;
    await transport.flush();
    _checkCurrent();
    if (!_addCodeCatchUpAnnounced) {
      _addCodeCatchUpAnnounced = true;
      final state = await transport.protocol.store.readSnapshot();
      final saved = state['addCodeOwner'];
      final pair =
          saved?['qr']?['pair_id'] ??
          saved?['offer']?['body']?['invitation']?['body']?['qr']?['pair_id'];
      if (_addCodeEvidencePair != pair &&
          saved?['state'] != 'terminal' &&
          pair is String) {
        AddCodeDelivery.reconnected(transport.protocol.store.binding, pair);
      }
    }
  }

  /// Dispatch notices while registration retires the predecessor session.
  Future<Map<String, dynamic>> membershipRevisionFrame() =>
      _serial(() => _nextReply(membershipRevision: true));

  Future<Map<String, dynamic>> _nextReply({
    bool membershipRevision = false,
    void Function()? onUnauthenticated,
  }) async {
    for (var skipped = 0; skipped < 128; skipped++) {
      final frame = await _nextFrame();
      if (membershipRevision &&
          (frame['type'] == 'error' || frame['type'] == 'stored')) {
        return frame;
      }
      // The transport already matched this named refusal to its envelope, so
      // no receipt has to eliminate the other candidates first.
      if (frame['type'] == 'publish_refused') {
        _mailboxFailure('idempotency_conflict');
      }
      if (frame['type'] == 'error') {
        if (frame['code'] == 'idempotency_conflict') {
          await _awaitRefusalReceipts();
        }
        _mailboxFailure(
          frame['code'],
          onUnauthenticated:
              frame.length == 2 && frame['code'] == 'unauthenticated'
              ? onUnauthenticated
              : null,
        );
      }
      if (frame['type'] == 'pair') {
        final request = _offerRequest;
        if (request == null) protocolFail('forbidden');
        _offer = _codeOffer
            ? await _openCodeOffer(frame, request)
            : await openHermesE2eOffer(frame, transport.protocol, request);
        continue;
      }
      if (frame['type'] == 'add_code_notice') {
        await _codeNotice(frame);
        continue;
      }
      if (frame['type'] == 'add_auto_notice') {
        await _autoNotice(frame);
        continue;
      }
      if (frame['type'] == 'stored') {
        exact(frame, ['type', 'id', 'hash', 'expires']);
        requireHex(frame['id'], 16);
        requireHex(frame['hash'], 32);
        requireInteger(frame['expires']);
        continue;
      }
      return frame;
    }
    protocolFail('limit_exceeded');
  }

  /// A refusal can arrive before the receipts of seals published alongside
  /// the refused one. Each such receipt exonerates only its own seal; a
  /// repeated refusal (an unreceipted seal is republished) exonerates none.
  /// Read both while more than one candidate remains. Any other frame ends
  /// the search, because this reader is retired either way.
  Future<void> _awaitRefusalReceipts() async {
    for (
      var skipped = 0;
      transport.unreceiptedPublications > 1 && skipped < 128;
      skipped++
    ) {
      final frame = await _nextFrame();
      // A refusal named meanwhile belongs to another seal. Retire that seal
      // here, so the bare one is still attributed among the remaining ones.
      if (frame['type'] == 'publish_refused') {
        await transport.retireRefusedPublication();
        continue;
      }
      if (frame['type'] != 'stored' &&
          (frame['type'] != 'error' ||
              frame['code'] != 'idempotency_conflict')) {
        return;
      }
    }
  }

  Never _mailboxFailure(Object? code, {void Function()? onUnauthenticated}) {
    final capacity = const {
      'quota_exceeded',
      'cloud_storage_quota_exceeded',
      'mailbox_drain_limit',
      'mailbox_unavailable',
    }.contains(code);
    // The stream fence refuses a seal whose stored receipt has expired. That
    // envelope can never be admitted again, so it is a terminal refusal.
    final conflict = code == 'idempotency_conflict';
    final Object error = conflict
        ? HermesE2eRequestConflict(mailbox: true, requestId: _requestId)
        : capacity
        ? HermesMailboxCapacityException(
            unavailable: code == 'mailbox_unavailable',
          )
        : const FormatException('mailbox_unavailable');
    AppLogger.instance.event(
      LogEvents.apiHermesConnectDegraded,
      fields: {
        'stage': LogValue.token('mailbox_reply'),
        'reason': LogValue.token(
          conflict ? 'idempotency_conflict' : 'mailbox_unavailable',
        ),
        'gateway': LogValue.ref(
          LogRef.gateway(transport.protocol.store.binding),
        ),
        'operation': LogValue.token(
          _offerRequest == null ? 'poll' : 'pair_offer',
        ),
        'relayCode': LogValue.token(
          capacity ||
                  conflict ||
                  _connectorRefusalCodes.contains(code) ||
                  const {
                    'unknown_operation',
                    'invalid_envelope',
                    'temporarily_unavailable',
                  }.contains(code)
              ? code as String
              : 'unclassified',
        ),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          error is LoggableError
              ? error.errorCode
              : AppErrorCode.asyncReadFailed,
        ),
      },
    );
    if (onUnauthenticated != null &&
        transport.protocol.store.isCurrentGeneration) {
      onUnauthenticated();
    }
    throw error;
  }

  Future<void> _eraseDelivered() async {
    // A pending cleanup has no crypto authority. Keep one exact ACK owner;
    // a later poll erases any newly admitted suffix after this ACK arrives.
    if (_deferredErase != null) return;
    final state = await transport.protocol.store.readSnapshot();
    if (transport.protocol.store.oldEpochReleaseReady(state)) {
      _scheduleOldEpochRelease();
    }
    final body = protocolMap(state['list']['body']);
    final sender = body['connector']['id'] as String;
    final through = (state['streams']?[sender]?['through'] as int?) ?? 0;
    final epoch = body['epoch'] as int;
    if (epoch != _erasedEpoch) _erasedThrough = 0;
    if (through <= _erasedThrough) return;
    _checkCurrent();
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'stage': LogValue.token('mailbox_erase'),
        'state': LogValue.token('started'),
        'count': LogValue.count(through - _erasedThrough),
      },
    );
    // Admission and repository apply are durable before relinquishing this
    // recipient's relay copy. Other devices retain their independent copies.
    final defer = transport.protocol.addAutoEnabled;
    if (defer) _deferredErase = (epoch: epoch, through: through);
    mailbox.send({
      'type': 'erase',
      'epoch': body['epoch'],
      'sender': sender,
      'through': through,
    });
    if (defer) {
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('mailbox_erase'),
          'state': LogValue.token('ack_deferred'),
          'count': LogValue.count(through),
        },
      );
      return;
    }
    final reply = await _nextReply();
    exact(reply, ['type']);
    if (reply['type'] != 'erased') protocolFail('invalid_shape');
    _eraseAcknowledged(epoch, through);
  }

  void _eraseAcknowledged(int epoch, int through) {
    _erasedThrough = through;
    _erasedEpoch = epoch;
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'stage': LogValue.token('mailbox_erase'),
        'state': LogValue.token('ok'),
        'count': LogValue.count(through),
      },
    );
  }

  // Independent reader: an old-epoch timeout must never hold the RPC queue.
  void _scheduleOldEpochRelease() {
    if (_oldEpochReleaseBusy || _requestId != null) return;
    _oldEpochReleaseBusy = true;
    runDetachedAction(
      event: LogEvents.syncOldEpochReleaseFailed,
      action: () async {
        HermesMailboxSession? session;
        var finished = false;
        try {
          await Future<void>.delayed(Duration.zero);
          if (_closed) return;
          final store = transport.protocol.store;
          final state = await store.readSnapshot();
          if (_closed || !store.oldEpochReleaseReady(state)) return;
          final route = protocolMap(state['mailbox']);
          await store.releaseOldEpochCopies(
            state,
            checkCurrent: () {
              _checkCurrent();
              if (_closed) protocolFail('mailbox_unavailable');
            },
            exchange: (frame) async {
              session ??= await oldEpochConnect(
                url: route['url'] as String,
                binding: store.binding,
                endpoint: transport.protocol.endpoint,
                sign: transport.protocol.sign,
                epoch: state['list']['body']['epoch'] as int,
                routing: route['routing'] as String,
              );
              if (finished || _closed) {
                await session!.close();
                protocolFail('mailbox_unavailable');
              }
              _checkCurrent();
              session!.send(frame);
              return session!.next();
            },
          );
        } finally {
          finished = true;
          try {
            await session?.close();
          } finally {
            _oldEpochReleaseBusy = false;
          }
        }
      },
    );
  }

  /// Catch-up owns a deadline per committed batch, independent of an RPC's
  /// response budget. Only authenticated cursor progress renews that deadline.
  Future<void> catchUp() => _serial(_catchUp);

  Future<void> _catchUp() async {
    if (!_mailboxHasMore) return;
    final watch = Stopwatch()..start();
    var batches = 0;
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'stage': LogValue.token('mailbox_catch_up'),
        'state': LogValue.token('started'),
        'budgetMs': LogValue.elapsed(InteractionBudgets.hermesRead),
        'gateway': LogValue.ref(
          LogRef.gateway(transport.protocol.store.binding),
        ),
      },
    );
    while (_mailboxHasMore) {
      final before = (epoch: _erasedEpoch, through: _erasedThrough);
      final work = () async {
        await _poll();
        if (_mailboxHasMore &&
            _erasedEpoch == before.epoch &&
            _erasedThrough <= before.through) {
          final error = TimeoutException('Mailbox catch-up made no progress');
          AppLogger.instance.event(
            LogEvents.apiHermesConnectTimedOut,
            fields: {
              'stage': LogValue.token('mailbox_catch_up'),
              'reason': LogValue.token('no_progress'),
              'gateway': LogValue.ref(
                LogRef.gateway(transport.protocol.store.binding),
              ),
              'through': LogValue.count(_erasedThrough),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.providerTimeout),
            },
          );
          throw error;
        }
      }();
      try {
        await bounded(
          work,
          within: InteractionBudgets.hermesRead,
          onTimeout: LogEvents.apiHermesConnectTimedOut,
          fields: {
            'stage': LogValue.token('mailbox_catch_up'),
            'budgetMs': LogValue.elapsed(InteractionBudgets.hermesRead),
            'count': LogValue.count(batches),
            'gateway': LogValue.ref(
              LogRef.gateway(transport.protocol.store.binding),
            ),
          },
        );
      } on TimeoutException {
        // A deadline does not cancel _poll. Retire the socket and join its
        // reader before allowing serial ownership to pass to another caller.
        _closed = true;
        await mailbox.close();
        try {
          await work;
        } on Object catch (error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.apiHermesConnectTimedOut
                : LogEvents.apiHermesConnectDegraded,
            fields: {
              'stage': LogValue.token('mailbox_catch_up_join'),
              'gateway': LogValue.ref(
                LogRef.gateway(transport.protocol.store.binding),
              ),
              'reason': LogValue.token(e2eFailureReason(error)),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                error is LoggableError
                    ? error.errorCode
                    : AppErrorCode.asyncReadFailed,
              ),
            },
          );
        }
        rethrow;
      }
      batches++;
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('mailbox_catch_up'),
          'state': LogValue.token(_mailboxHasMore ? 'progress' : 'ok'),
          'count': LogValue.count(batches),
          'through': LogValue.count(_erasedThrough),
          'gateway': LogValue.ref(
            LogRef.gateway(transport.protocol.store.binding),
          ),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
    }
  }

  Future<void> _drain() async {
    final pending = await transport.pending();
    var state = await _drainWaitingAutoPlans();
    if (pending.isEmpty) return;
    final disposable = <Map<String, dynamic>>[];
    for (var index = 0; index < pending.length; index++) {
      final payload = pending[index];
      _checkCurrent();
      // A reconnect can replay a plan before the matching protocol reply.
      // Retain its authenticated inbox entry so that reply can reach the reader
      // without attempting staging under deliberately withdrawn authority.
      if (_deferAutoPlanForNegotiation(payload, state)) continue;
      final requestId = payload['request_id'] as String?;
      final registered = state['durableResultOwners']?[requestId] != null;
      final owner = _durableReplyOwner(state, requestId);
      if (registered &&
          owner == null &&
          _responses.contains(payload['operation'])) {
        await transport.discardMismatchedReply(payload);
        AppLogger.instance.event(
          LogEvents.apiHermesPathObserved,
          fields: {
            'stage': LogValue.token('request_reply'),
            'requestId': LogValue.ref(LogRef.opaque(requestId!)),
            'state': LogValue.token('dropped'),
            'reason': LogValue.token('fingerprint_mismatch'),
          },
        );
        continue;
      }
      if (owner != null && _responses.contains(payload['operation'])) {
        if (isRequestActive(requestId)) continue;
        final matches = pending.where(
          (p) =>
              p['request_id'] == requestId &&
              _responses.contains(p['operation']),
        );
        if (matches.any(
          (p) => canonicalString(p) != canonicalString(payload),
        )) {
          protocolFail('idempotency_conflict');
        }
        final disposition = await _settleDurableReply(state, owner, payload);
        if (disposition == HermesE2eReplyDisposition.obsolete ||
            disposition == HermesE2eReplyDisposition.settled) {
          _logLateReply(
            owner,
            requestId!,
            replayed: disposition == HermesE2eReplyDisposition.settled,
          );
        }
        state = await transport.protocol.store.readSnapshot();
        continue;
      }
      if ((payload['operation'] as String).startsWith('trusted_add_auto_') &&
          payload['operation'] != 'trusted_add_auto_device_added') {
        await _autoAppReply(payload);
      }
      final applyStream = applyStreamBatch;
      final operation = payload['operation'] as String;
      if (applyStream != null && {'live', 'event'}.contains(operation)) {
        if (disposable.isNotEmpty) {
          await transport.appliedBatch(disposable);
          disposable.clear();
        }
        final run = <Map<String, dynamic>>[payload];
        while (run.length < 32 &&
            index + 1 < pending.length &&
            pending[index + 1]['operation'] == operation) {
          run.add(pending[++index]);
        }
        final watch = Stopwatch()..start();
        await transport.applyStreamBatch(run, (payloads, current) async {
          _checkCurrent();
          await applyStream(payloads, current);
          _checkCurrent();
        }, listHash: state['listHash'] as String);
        _checkCurrent();
        AppLogger.instance.event(
          LogEvents.apiHermesPathObserved,
          fields: {
            'stage': LogValue.token('mailbox_apply'),
            'gateway': LogValue.ref(
              LogRef.gateway(transport.protocol.store.binding),
            ),
            'state': LogValue.token('ok'),
            'operation': LogValue.token(operation),
            'count': LogValue.count(run.length),
            'durationMs': LogValue.elapsed(watch.elapsed),
          },
        );
        state = await transport.protocol.store.readSnapshot();
        continue;
      }
      if (payload['operation'] == 'trusted_add_status_result' &&
          payload['request_id'] ==
              payload['body']?['approval']?['body']?['approval_action_id']) {
        // The fire-and-observe approval uses its durable action as request ID.
        // Its authenticated reply is evidence even without a waiting RPC.
        final status = protocolMap(payload['body']);
        validateAddCodeOwnerStatus(status);
        AddCodeDelivery.authenticated(
          transport.protocol.store.binding,
          status['pair_id'] as String,
          status,
        );
      }
      if (payload['operation'] == 'membership_plan' &&
          payload['body']?['plan_binding'] != null) {
        final plan = protocolMap(payload['body']);
        _rememberAddCodePlan(plan);
      }
      final pair = payload['body']?['pair_id'];
      if (pair is String &&
          payload['operation'] != 'trusted_add_status_result') {
        AddCodeDelivery.delivered(
          transport.protocol.store.binding,
          pair,
          payload['request_id'] as String,
        );
      }
      final unrequested =
          state['pendingRequests']?[payload['request_id']] == null;
      // Only replies without repository effects can bypass apply. In particular,
      // prompt receipts, orphaned sends, snapshots and membership still apply.
      final discard =
          unrequested &&
          (_disposableResponses.contains(payload['operation']) ||
              payload['operation'] == 'actions_result' &&
                  payload['body']['type'] == 'message_accepted');
      final batchSettlement = discard || payload['operation'] == 'live';
      // Scope, membership and request effects keep their original settlement
      // boundaries. Only idempotent event/live application shares a commit.
      if (!batchSettlement && disposable.isNotEmpty) {
        await transport.appliedBatch(disposable);
        disposable.clear();
        state = await transport.protocol.store.readSnapshot();
      }
      if (payload['operation'] == 'device_scope' &&
          payload['body']['endpoint'] == transport.protocol.endpoint) {
        await transport.protocol.store.transaction((s) async {
          s['appScope'] = payload['body']['scope'];
        });
      }
      final history =
          payload['operation'] == 'history_import_v1_result' ||
          payload['operation'] == 'error' &&
              state['historyRequests']?[payload['request_id']] != null;
      final cancelled = await acceptMembershipCancellation(
        transport.protocol,
        payload,
      );
      final previousProposal = state['normalProposal'];
      final settlement = discard || cancelled ? null : await apply(payload);
      _checkCurrent();
      if (!discard && unrequested) {
        await transport.protocol.store.recordEpochReconciliation(
          payload,
          state['listHash'] as String,
        );
      }
      if (!discard) state = await transport.protocol.store.readSnapshot();
      if (payload['operation'] == 'membership_plan' &&
          state['r7Survivors']?[payload['body']['plan_id']]?['proposal'] !=
              null) {
        // The runtime authenticates this plan against its signed automatic-add start.
        // Its exact connector echo can settle the already staged proposal,
        // just as a QR-add bound plan does; no second App request is needed.
        _rememberAddCodePlan(protocolMap(payload['body']));
      }
      if (payload['operation'] == 'membership_plan' &&
          (payload['body']?['plan_binding'] != null ||
              state['r7Survivors']?[payload['body']['plan_id']]?['proposal'] !=
                  null) &&
          state['normalProposal'] == payload['body']['plan_id'] &&
          state['normalProposal'] != previousProposal) {
        // Survivor staging is durable now. Publish alongside the owner's
        // outstanding approval, before waiting for the relay erase receipt.
        await transport.flush();
      }
      final requested =
          state['pendingRequests']?[payload['request_id']] != null;
      final response = _responses.contains(payload['operation']);
      final active =
          requested && isRequestActive(payload['request_id'] as String?);
      if (response) {
        AppLogger.instance.event(
          LogEvents.apiHermesPathObserved,
          fields: {
            'stage': LogValue.token('request_reply'),
            'operation': LogValue.token(payload['operation'] as String),
            'outboxSettlement': LogValue.token(settlement ?? 'no_match'),
            'gateway': LogValue.ref(
              LogRef.gateway(transport.protocol.store.binding),
            ),
            'requestId': LogValue.ref(
              LogRef.opaque(payload['request_id'] as String),
            ),
            'state': LogValue.token(active ? 'accepted' : 'dropped'),
            'repositoryApplyAttempted': LogValue.flag(!discard),
            'pendingRequest': LogValue.flag(requested),
            'inboxDisposition': LogValue.token(
              active ? 'retained' : 'consumed',
            ),
            'replyKind': LogValue.token(
              !requested &&
                      !_expiredRequests.contains(payload['request_id']) &&
                      const {
                        'events_result',
                        'conversations_result',
                      }.contains(payload['operation'])
                  ? 'snapshot'
                  : 'request',
            ),
            'late': LogValue.flag(
              _expiredRequests.contains(payload['request_id']),
            ),
            'reason': LogValue.token(
              active ? 'matching_request' : 'inactive_request',
            ),
          },
        );
      }
      if (!response ||
          !active ||
          history && !_activeHistoryRequests.contains(payload['request_id']) ||
          (payload['operation'] == 'agent_credentials_v1_result' ||
                  payload['operation'] == 'error' &&
                      (payload['body']['code'] as String).startsWith(
                        'credentials_',
                      )) &&
              !_activeCredentialRequests.contains(payload['request_id'])) {
        if (batchSettlement) {
          disposable.add(payload);
        } else {
          await transport.applied(payload);
          state = await transport.protocol.store.readSnapshot();
        }
      }
    }
    if (disposable.isNotEmpty) await transport.appliedBatch(disposable);
  }

  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body, {
    String? requestId,
    Map<String, Object?>? resultOwner,
  }) =>
      _request(operation, body, requestId: requestId, resultOwner: resultOwner);

  /// The QR is a single-recipient bootstrap reply, never a normal App result.
  @override
  Future<Map<String, dynamic>> pairOffer(
    String actionId, {
    Map<String, dynamic>? codeRequest,
  }) => _serial(() async {
    _offerRequest = actionId;
    _codeOffer = codeRequest != null;
    _offer = null;
    try {
      await transport.enqueue(
        codeRequest == null ? 'pair_offer' : 'trusted_add_offer',
        codeRequest ?? {'clientActionId': actionId, 'admin': false},
        requestId: actionId,
      );
      await transport.flush();
      final work = () async {
        while (_offer == null) {
          await _poll();
          final errors = (await transport.pending()).where(
            (p) => p['request_id'] == actionId && p['operation'] == 'error',
          );
          if (errors.isNotEmpty) {
            final refusal = errors.first;
            await transport.applied(refusal);
            throw HermesE2eRemoteRefusal(
              refusal['body']['code'],
              operation: 'pair_offer',
              requestId: actionId,
            );
          }
          if (_offer == null) {
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
          _checkCurrent();
        }
        return _offer!;
      }();
      try {
        return await bounded(
          work,
          within: const Duration(seconds: 15),
          onTimeout: LogEvents.apiHermesConnectTimedOut,
        );
      } on TimeoutException {
        _closed = true;
        await mailbox.close();
        try {
          await work;
        } on Object catch (error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.apiHermesConnectTimedOut
                : LogEvents.apiHermesConnectDegraded,
            fields: {
              'stage': LogValue.token('pair_timeout_join'),
              'gateway': LogValue.ref(
                LogRef.gateway(transport.protocol.store.binding),
              ),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                error is LoggableError
                    ? error.errorCode
                    : AppErrorCode.asyncReadFailed,
              ),
              if (error is LoggableError) ...error.fields,
              'reason': LogValue.token(e2eFailureReason(error)),
            },
          );
        }
        throw TimeoutException('Pair offer unconfirmed');
      }
    } finally {
      _offerRequest = null;
      _codeOffer = false;
      _offer = null;
    }
  });

  Future<Map<String, dynamic>> _openCodeOffer(
    Map<String, dynamic> frame,
    String actionId,
  ) async {
    final payload = await openHermesAddCode(frame, transport.protocol);
    if (payload['operation'] != 'offer') protocolFail('invalid_shape');
    final body = protocolMap(payload['body']);
    exact(body, ['offer', 'ticket']);
    if (body['offer']['body']['offer_action_id'] != actionId ||
        body['offer']['body']['invitation']['body']['qr']['pair_id'] !=
            frame['pair_id']) {
      protocolFail('scope_mismatch');
    }
    return body;
  }

  /// Publishes/deletes exact ciphertext through the same single mailbox reader.
  Future<Map<String, dynamic>> addCodeFrame(Map<String, dynamic> frame) =>
      _serial(() async {
        mailbox.send(frame);
        for (var n = 0; n < 128; n++) {
          final response = await _nextFrame();
          if (response['type'] == 'add_code_notice') {
            await _codeNotice(response);
            continue;
          }
          if (response['type'] == 'stored') continue;
          // A named refusal answers an earlier publication, never this frame.
          if (response['type'] == 'publish_refused') {
            _mailboxFailure('idempotency_conflict');
          }
          if (response['type'] == 'error') {
            protocolFail(
              response['code'] == 'locator_capacity'
                  ? 'locator_capacity'
                  : 'unavailable',
            );
          }
          return response;
        }
        return protocolFail('limit_exceeded');
      });

  /// Creates the ciphertext-only grant before any chunk upload and returns
  /// the recipients it names. The relay keeps an unexpired matching grant.
  Future<List<String>> reserveBlob(Map<String, dynamic> manifest) =>
      _serial(() async {
        validateMediaManifest(manifest);
        final s = await transport.protocol.store.readSnapshot();
        if (manifest['binding'] != transport.protocol.store.binding ||
            manifest['epoch'] != s['list']['body']['epoch']) {
          protocolFail('stale_epoch');
        }
        final recipients = [s['list']['body']['connector']['id'] as String];
        mailbox.send({
          'type': 'blob_reserve',
          'file_id': manifest['file_id'],
          'chunks': manifest['chunks'],
          'recipients': recipients,
        });
        for (var attempt = 0; attempt < 128; attempt++) {
          final reply = await _nextFrame();
          if (reply['type'] == 'stored') continue;
          exact(reply, ['type']);
          if (reply['type'] != 'blob_reserved') protocolFail('forbidden');
          return recipients;
        }
        protocolFail('limit_exceeded');
      });

  /// HTTPS proofs are scoped to the current WSS session and immutable grant.
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) => _serial(() => mailbox.blob(method, file, index, sealed: sealed));

  Future<void> close() async {
    _closed = true;
    onClosing?.call();
    await _codeFrames?.cancel();
    await mailbox.close();
    await _tail;
  }
}

/// The deadline ended one request, with its reader joined. Runtime may retain
/// this actor only while framing/ownership has not subsequently closed it.
final class HermesE2eRequestTimeout extends TimeoutException {
  HermesE2eRequestTimeout._(this._gateway)
    : super('Mailbox result unconfirmed');
  final HermesE2eGateway _gateway;
  bool get gatewayIsHealthy => !_gateway._closed;
}

// These replies carry no unsolicited snapshot or durable repository effect.
const _disposableResponses = {
  'trusted_add_auto_offer_result',
  'trusted_add_auto_authorization_result',
  'trusted_add_auto_approve_result',
  'trusted_add_auto_cancel_result',
  'membership_leave_result',
  'membership_leaves_result',
  'device_profile_set_result',
  'device_profiles_result',
  'protocol_result',
  'capability_result',
  'app_ack_result',
  'media_result',
  'conversation_result',
  'recovery_discard_result',
  'trusted_add_status_result',
};

const _responses = {
  'trusted_add_auto_offer_result',
  'trusted_add_auto_authorization_result',
  'trusted_add_auto_approve_result',
  'trusted_add_auto_cancel_result',
  'membership_leave_result',
  'membership_leaves_result',
  'device_profile_set_result',
  'device_profiles_result',
  'trusted_add_status_result',
  'recovery_discard_result',
  'agent_credentials_v1_result',
  'history_import_v1_result',
  'actions_result',
  'app_ack_result',
  'protocol_result',
  'capability_result',
  'media_result',
  'membership_plan',
  'membership_result',
  'conversation_result',
  'conversations_result',
  'events_result',
  'error',
};

const _resultFor = {
  'trusted_add_auto_offer': 'trusted_add_auto_offer_result',
  'trusted_add_auto_authorization_get': 'trusted_add_auto_authorization_result',
  'trusted_add_auto_approve': 'trusted_add_auto_approve_result',
  'trusted_add_auto_cancel': 'trusted_add_auto_cancel_result',
  'membership_leave': 'membership_leave_result',
  'membership_leaves': 'membership_leaves_result',
  'device_profile_set': 'device_profile_set_result',
  'device_profiles': 'device_profiles_result',
  'trusted_add_status': 'trusted_add_status_result',
  'trusted_add_approve': 'trusted_add_status_result',
  'trusted_add_cancel': 'trusted_add_status_result',
  'recovery_discard': 'recovery_discard_result',
  'agent_credentials_v1': 'agent_credentials_v1_result',
  'history_import_v1': 'history_import_v1_result',
  'actions': 'actions_result',
  'app_ack': 'app_ack_result',
  'protocol': 'protocol_result',
  'capability': 'capability_result',
  'conversations': 'conversations_result',
  'events': 'events_result',
  'patch_conversation': 'conversation_result',
  'delete_conversation': 'conversation_result',
  'media_intent': 'media_result',
  'media_status': 'media_result',
  'media_cancel': 'media_result',
  'membership_prepare': 'membership_plan',
  'key_proposal': 'membership_plan',
  'membership_commit': 'membership_result',
  'membership_cancel': 'membership_plan',
};

/// The local outbox or relay refused an immutable envelope/request identity.
final class HermesE2eRequestConflict with LoggableError implements Exception {
  HermesE2eRequestConflict({
    this.mailbox = false,
    this.retained = false,
    this.requestId,
  });
  final String? requestId;
  final bool mailbox;
  final bool retained;
  @override
  Map<String, LogValue> get fields => {
    if (mailbox) 'relayCode': LogValue.token('idempotency_conflict'),
  };
  @override
  String get errorCode => AppErrorCode.hermesRequestConflict;
}

/// A confirmed mailbox refusal, distinct from a decode error or timeout.
final class HermesMailboxCapacityException
    with LoggableError
    implements Exception {
  const HermesMailboxCapacityException({this.unavailable = false});
  final bool unavailable;
  @override
  String get errorCode => unavailable
      ? AppErrorCode.hermesMailboxUnavailable
      : AppErrorCode.hermesMailboxFull;
}

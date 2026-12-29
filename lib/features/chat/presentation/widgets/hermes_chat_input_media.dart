// SPDX-License-Identifier: MIT
part of 'hermes_chat_input.dart';

enum _HermesMediaWork { picker, voice, send }

/// Identity, rather than a flag, keeps late cleanup from freeing newer work.
final class _HermesMediaOwner {
  _HermesMediaOwner(this.kind);
  final _HermesMediaWork kind;
  bool cleanupPending = false;
}

/// One hold-to-record take: the recorder that owns it, the epoch that decides
/// whether it is still current, and the three settlements the shared control
/// and the encrypted vault wait on.
///
/// [release] is the vault's lifetime hold. The recorder keeps the plaintext
/// temporary file alive until it completes, so every exit path — sent,
/// discarded, failed, abandoned — must complete it exactly once.
final class _HermesVoiceTake {
  _HermesVoiceTake({
    required this.recorder,
    required this.epoch,
    required this.isCurrent,
    required this.release,
    required this.owner,
  });

  final HermesVoiceRecorderPort recorder;
  final int epoch;
  final bool Function() isCurrent;
  final Completer<void> release;
  final _HermesMediaOwner owner;

  /// Answers once capture begins or a known refusal can be reported.
  final started = Completer<ComposerVoiceStartResult>();
  bool hasStarted = false;
  final finishing = Completer<void>();
  final finished = Completer<void>();

  void finishRequested() {
    if (!finishing.isCompleted) finishing.complete();
  }

  /// Completes with the stored asset, or null when the take produced nothing.
  final result = Completer<HermesStoredMedia?>();

  void begin() {
    if (!started.isCompleted) {
      hasStarted = true;
      started.complete(const ComposerVoiceStartResult.started());
    }
  }

  void deliver(HermesStoredMedia asset) {
    if (!result.isCompleted) result.complete(asset);
  }

  /// Unblocks every waiter. Idempotent, and safe to call from a `finally`.
  void refuse(
    ComposerVoiceStartReason reason, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    finishRequested();
    owner.cleanupPending = true;
    if (!started.isCompleted) {
      started.complete(
        ComposerVoiceStartResult.refused(
          reason,
          error: error,
          stackTrace: stackTrace,
        ),
      );
    }
  }

  void settle() {
    refuse(
      isCurrent()
          ? ComposerVoiceStartReason.nativeStartFailed
          : ComposerVoiceStartReason.ownerStale,
    );
    if (!result.isCompleted) result.complete(null);
  }
}

/// Adapts the Hermes vault recorder to the neutral composer recorder port.
///
/// The Hermes recorder owns one long-lived `record()` call for the whole take,
/// while the shared control speaks start/stop/cancel; this adapter is the only
/// place that bridge lives, so the Hermes surface reuses the chat state machine
/// instead of growing a second one.
final class _HermesRecorderPort
    implements
        ComposerVoiceRecorderPort<HermesStoredMedia>,
        ComposerVoiceAdmissionPort {
  _HermesRecorderPort(this._host);

  final _HermesComposerMedia _host;
  final _nativeState =
      StreamController<ComposerRecorderNativeState>.broadcast();

  _HermesVoiceTake? _take;
  bool mediaOwnerBusy = false;
  bool Function()? _permissionOwner;

  @override
  Stream<ComposerRecorderNativeState> get nativeStateChanges =>
      _nativeState.stream;

  void emitNativeState(ComposerRecorderNativeState state) {
    if (!_nativeState.isClosed) _nativeState.add(state);
  }

  Future<void> dispose() => _nativeState.close();

  @override
  Future<bool> hasPermission() async {
    final account = _host._accountIdentity;
    final owner = _host._uiOwner;
    final epoch = _host._mediaEpoch;
    _permissionOwner = () =>
        epoch == _host._mediaEpoch && _host._ownsUi(account, owner);
    final recorder = _host.widget.voiceRecorder;
    if (recorder == null) return false;
    return recorder.hasPermission();
  }

  @override
  ComposerVoiceStartReason? get admissionReason => _host._voiceAdmissionReason;

  @override
  void reportRefusal(ComposerVoiceStartReason reason) {
    AppLogger.instance.event(
      LogEvents.chatRecordingAdmissionBlocked,
      fields: {
        'surface': LogValue.token('hermes'),
        'reason': LogValue.token(
          mediaOwnerBusy &&
                  reason == ComposerVoiceStartReason.vaultAdmissionClosed
              ? 'media_owner_busy'
              : reason.token,
        ),
      },
    );
  }

  @override
  String refusalMessage(
    ComposerVoiceStartReason reason,
    AppLocalizations l10n,
  ) => mediaOwnerBusy && reason == ComposerVoiceStartReason.vaultAdmissionClosed
      ? l10n.agentMediaOwnerBusy(AgentIdentityScope.nameOf(_host.context))
      : switch (reason) {
          ComposerVoiceStartReason.mediaBusy ||
          ComposerVoiceStartReason.cleanupPending => l10n.voiceRecordingBusy,
          ComposerVoiceStartReason.sending => l10n.agentActionBusy(
            AgentIdentityScope.nameOf(_host.context),
          ),
          ComposerVoiceStartReason.permissionDenied =>
            l10n.microphonePermissionDenied,
          ComposerVoiceStartReason.nativeStartFailed =>
            l10n.voiceRecordingStartFailed,
          ComposerVoiceStartReason.draftsPresent =>
            l10n.voiceRecordingClearAttachments,
          ComposerVoiceStartReason.replySelected =>
            l10n.voiceRecordingClearReply,
          ComposerVoiceStartReason.userCancelled => l10n.agentProgressCancelled,
          ComposerVoiceStartReason.disabled ||
          ComposerVoiceStartReason.recorderMissing ||
          ComposerVoiceStartReason.vaultAdmissionClosed ||
          ComposerVoiceStartReason.ownerStale => l10n.agentProblemUnavailable(
            AgentIdentityScope.nameOf(_host.context),
          ),
        };

  @override
  Future<bool> start({required VoidCallback onMaxDuration}) async =>
      (await startWithReason(onMaxDuration: onMaxDuration)).didStart;

  @override
  Future<ComposerVoiceStartResult> startWithReason({
    required VoidCallback onMaxDuration,
  }) {
    mediaOwnerBusy = false;
    final reason = _permissionOwner?.call() == false
        ? ComposerVoiceStartReason.ownerStale
        : admissionReason;
    if (reason != null) {
      return Future.value(ComposerVoiceStartResult.refused(reason));
    }
    final take = _host.beginVoiceTake();
    _take = take;
    // record() owns the temporary file until native work and queueing settle.
    unawaited(_host.runVoiceTake(take, onMaxDuration));
    return take.started.future;
  }

  @override
  Future<HermesStoredMedia?> stop() {
    final take = _take;
    if (take == null) return Future<HermesStoredMedia?>.value();
    take.finishRequested();
    take.recorder.stop();
    return take.result.future;
  }

  @override
  Future<void> cancel() async {
    final take = _take;
    final ownerStale = take == null
        ? _permissionOwner?.call() == false
        : !take.isCurrent();
    _permissionOwner = () => false;
    if (take == null) return;
    // Not awaited to completion: the take's own `finally` owns the temporary
    // file's removal, and a native release that stalls must never leave the
    // interaction wedged in `cancelling`.
    _host.cancelVoiceTake(
      take,
      reason: ownerStale
          ? ComposerVoiceStartReason.ownerStale
          : ComposerVoiceStartReason.userCancelled,
    );
  }

  /// Forgets a finished take so a later release cannot reach a dead recorder.
  void forget(_HermesVoiceTake take) {
    if (identical(_take, take)) _take = null;
  }
}

/// Maps the neutral composer diagnostics onto the existing recording events.
///
/// The surface field keeps Hermes takes separable from local-chat ones without
/// declaring a parallel event family.
final class _HermesRecordingObserver implements ComposerRecordingObserver {
  const _HermesRecordingObserver();

  @override
  void trace(
    String phase, {
    ComposerRecordingPhase? interactionState,
    bool? hasPermission,
    bool? started,
    bool? hasResult,
  }) {
    AppLogger.instance.event(
      LogEvents.chatRecordingStateTrace,
      fields: {
        'surface': LogValue.token('hermes'),
        'phase': LogValue.token(phase),
        if (interactionState != null)
          'recordingState': LogValue.name(interactionState),
        if (hasPermission != null)
          'hasPermission': LogValue.flag(hasPermission),
        if (started != null) 'started': LogValue.flag(started),
        if (hasResult != null) 'hasAudio': LogValue.flag(hasResult),
      },
    );
  }

  @override
  void startFailed(
    ComposerRecordingPhase phase, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    AppLogger.instance.event(
      LogEvents.chatRecordingStartFailed,
      fields: {
        'reason': LogValue.token('native_start_failed'),
        'surface': LogValue.token('hermes'),
        'phase': LogValue.name(phase),
      },
      error: error,
      stackTrace: stackTrace,
      localErrorDetail: false,
    );
  }

  @override
  void stopFailed(
    ComposerRecordingPhase phase, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    AppLogger.instance.event(
      LogEvents.chatRecordingStopFailed,
      fields: {
        if (error != null)
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.recordingStopFailed,
          )
        else ...{
          'reason': LogValue.token('native_stop_failed'),
          'errorCode': LogValue.errorCode(AppErrorCode.recordingStopFailed),
        },
        'surface': LogValue.token('hermes'),
        'phase': LogValue.name(phase),
      },
      error: error,
      stackTrace: stackTrace,
      localErrorDetail: false,
    );
  }

  @override
  void cancelFailed(
    ComposerRecordingPhase phase, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    AppLogger.instance.event(
      LogEvents.chatRecordingCancelFailed,
      fields: {
        'surface': LogValue.token('hermes'),
        'phase': LogValue.name(phase),
      },
      error: error,
      stackTrace: stackTrace,
      localErrorDetail: false,
    );
  }

  @override
  void interrupted({
    required ComposerRecordingPhase phase,
    required ComposerRecorderNativeState nativeState,
  }) {
    AppLogger.instance.event(
      LogEvents.chatRecordingStateDegraded,
      fields: {
        'surface': LogValue.token('hermes'),
        'phase': LogValue.name(phase),
        'nativeState': LogValue.name(nativeState),
      },
    );
  }

  @override
  void hapticFailed(String intensity, Object error, StackTrace stackTrace) {
    AppLogger.instance.event(
      LogEvents.uiActionFailed,
      fields: {
        'action': LogValue.token(switch (intensity) {
          'light' => 'haptic_light',
          'medium' => 'haptic_medium',
          'heavy' => 'haptic_heavy',
          'selection' => 'haptic_selection',
          _ => 'haptic_unknown',
        }),
        'errorCode': LogValue.errorCode(AppErrorCode.hapticFailed),
      },
      error: error,
      stackTrace: stackTrace,
      localErrorDetail: false,
    );
  }

  @override
  void releaseSubscription(Future<void> Function() cancel) {
    runDetachedAction(
      event: LogEvents.chatRecordingSubscriptionCleanupDegraded,
      within: InteractionBudgets.storage,
      action: cancel,
    );
  }
}

/// One staged attachment: the vault asset, the hold that keeps it alive, and
/// the bounded thumbnail decoded for its tile.
///
/// [release] is the asset's lifetime in the encrypted vault. Completing it is
/// what lets the picker's import finish and the vault collect an unsent file,
/// so every exit path — removed, sent, cancelled, disposed — completes it
/// exactly once.
final class _HermesMediaDraft {
  _HermesMediaDraft({required this.asset, required this.release});

  final HermesStoredMedia asset;
  final Completer<void> release;

  /// Bounded decode of the asset's plaintext, or null while it loads or when
  /// it could not be produced.
  ImageProvider<Object>? thumbnail;
  bool thumbnailRequested = false;

  /// True while this draft's queue write is in flight, so a cancellation does
  /// not release a hold the send still owns.
  bool sending = false;

  String get id => '${asset.version.assetId}:${asset.version.generation}';

  /// Drops the decoded bitmap and the vault hold. Idempotent.
  void settle() {
    final image = thumbnail;
    thumbnail = null;
    if (image != null) unawaited(image.evict());
    if (!release.isCompleted) release.complete();
  }
}

/// The composer's media half: picked drafts, the vault holds that keep them
/// alive, the hold-to-record take, and the send path they share.
///
/// It lives in the same library as [HermesChatInput] (this file is a `part`),
/// so the Hermes forbidden-import rule still sees every import this surface
/// uses; the split is a size and readability boundary, not a dependency seam.
mixin _HermesComposerMedia on State<HermesChatInput> {
  /// Implemented by the composer state itself.
  TextEditingController get _controller;
  int get _composerRevision;
  void _attachmentsChanged();
  Object get _accountIdentity;
  Object get _uiOwner;
  bool _ownsUi(Object accountIdentity, Object uiOwner);
  void _showSendFailure(Object error);

  bool _sending = false;
  final _mediaOwners = <_HermesMediaOwner>{};
  _HermesVoiceTake? _voiceTake;
  bool get _mediaBusy => _mediaOwners.isNotEmpty;
  bool get _sendingMedia =>
      _mediaOwners.any((owner) => owner.kind == _HermesMediaWork.send);

  void _finishMediaOwner(_HermesMediaOwner owner) {
    _mediaOwners.remove(owner);
    if (mounted) setState(() {});
  }

  int _mediaEpoch = 0;

  /// Staged attachments in pick order. One send is one message per entry.
  final List<_HermesMediaDraft> _drafts = [];

  /// The hold-to-record take's vault hold. Picked files each own theirs.
  Completer<void>? _draftReleased;
  HermesVoiceRecorderPort? _activeRecorder;

  /// Latest microphone loudness of the take in flight, 0..1.
  ///
  /// A notifier rather than composer state: the waveform repaints ten times a
  /// second and must not drag the text field and command panel with it.
  final _amplitude = ValueNotifier<double>(0);
  late final _HermesRecorderPort _recorderPort = _HermesRecorderPort(this);
  static const _recordingObserver = _HermesRecordingObserver();

  /// True once the current take already told the user why it ended, so the
  /// shared control's generic outcome message does not stack on top of it.
  bool _voiceFeedbackShown = false;

  bool _withinUploadLimit(HermesStoredMedia asset) {
    final maximum =
        AgentIdentityScope.profileOf(context).maxUploadBytes ??
        hermesMediaMaximumBytes;
    final size = asset.size;
    if (size != null && size <= maximum) return true;
    if (size == null &&
        AgentIdentityScope.profileOf(context).maxUploadBytes == null) {
      return true;
    }
    AppLogger.instance.event(
      LogEvents.storageHermesMediaDegraded,
      fields: {
        'reason': LogValue.token(
          size == null ? 'agent_upload_size_unknown' : 'agent_upload_limit',
        ),
        'maxUploadBytes': LogValue.count(maximum),
        'errorRuntimeType': LogValue.errorType(
          const FormatException('upload_limit'),
        ),
        'errorCode': LogValue.errorCode(
          size == null
              ? AppErrorCode.attachmentMetadataInvalid
              : AppErrorCode.privateFileReadTooLarge,
        ),
      },
    );
    return false;
  }

  /// Drops every staged attachment and the take in flight.
  ///
  /// The one place a scope change, a route change, a disable and dispose all
  /// converge, so an imported-but-unsent file can never outlive the composer
  /// that imported it. A draft whose queue write is already in flight is left
  /// to [_sendMediaBatch], which owns its hold until that write settles.
  void _cancelMedia({
    ComposerVoiceStartReason reason = ComposerVoiceStartReason.ownerStale,
  }) {
    _mediaEpoch++;
    final take = _voiceTake;
    take?.refuse(reason);
    take?.settle();
    _activeRecorder?.cancel();
    if (take?.hasStarted == true) {
      // UI cancellation is immediate; the owner remains until record() joins
      // actual native release. A slide cancel is already in cancelling.
      _recorderPort.emitNativeState(ComposerRecorderNativeState.idle);
    }
    for (final draft in _drafts) {
      if (!draft.sending) draft.settle();
    }
    if (_drafts.isNotEmpty) _attachmentsChanged();
    _drafts.clear();
    if (!_sendingMedia) {
      final release = _draftReleased;
      if (release != null && !release.isCompleted) release.complete();
    }
  }

  /// Whether a new media or voice take may claim the composer.
  ///
  /// Stricter than the button's enabled rule: a full tray blocks a new
  /// acquisition but must not grey the attach button out.
  bool get _mayStartMedia =>
      widget.enabled &&
      !_mediaBusy &&
      !_sending &&
      _drafts.length < hermesMediaDraftsMaximum &&
      widget.replyTargetLocalMessageId == null;

  /// Whether a hold-to-record take may claim the composer.
  ///
  /// A voice take is sent on release and never becomes a draft, so it needs an
  /// empty tray rather than merely a free slot.
  bool get canStartVoice => _voiceAdmissionReason == null;

  ComposerVoiceStartReason? get _voiceAdmissionReason {
    if (!widget.enabled) return ComposerVoiceStartReason.disabled;
    if (widget.voiceRecorder == null) {
      return ComposerVoiceStartReason.recorderMissing;
    }
    if (!_ownsUi(_accountIdentity, _uiOwner)) {
      return ComposerVoiceStartReason.ownerStale;
    }
    if (_sending || _sendingMedia) return ComposerVoiceStartReason.sending;
    if (_mediaOwners.any((owner) => owner.cleanupPending)) {
      return ComposerVoiceStartReason.cleanupPending;
    }
    if (_mediaBusy) return ComposerVoiceStartReason.mediaBusy;
    if (_drafts.isNotEmpty) return ComposerVoiceStartReason.draftsPresent;
    if (widget.replyTargetLocalMessageId != null) {
      return ComposerVoiceStartReason.replySelected;
    }
    return null;
  }

  /// Called only after the port has applied the same rule as the mic.
  _HermesVoiceTake beginVoiceTake() {
    final recorder = widget.voiceRecorder!;
    final epoch = ++_mediaEpoch;
    final account = _accountIdentity;
    final uiOwner = _uiOwner;
    bool current() =>
        mounted && epoch == _mediaEpoch && _ownsUi(account, uiOwner);
    final release = Completer<void>();
    final owner = _HermesMediaOwner(_HermesMediaWork.voice);
    _draftReleased = release;
    _activeRecorder = recorder;
    _voiceFeedbackShown = false;
    final take = _HermesVoiceTake(
      recorder: recorder,
      epoch: epoch,
      isCurrent: current,
      release: release,
      owner: owner,
    );
    _voiceTake = take;
    setState(() => _mediaOwners.add(owner));
    return take;
  }

  /// Runs one take to completion. The vault's temporary plaintext file lives
  /// exactly as long as this call, so every exit goes through its `finally`.
  Future<void> runVoiceTake(
    _HermesVoiceTake take,
    VoidCallback onMaxDuration,
  ) async {
    final release = take.release;
    unawaited(_watchVoiceSettlement(take));
    StreamSubscription<double>? amplitude;
    try {
      amplitude = take.recorder.amplitudeChanges.listen((value) {
        if (mounted && take.isCurrent()) _amplitude.value = value;
      });
      await take.recorder.record(
        isCurrent: take.isCurrent,
        onCancel: () => cancelVoiceTake(take),
        onState: (state) => _voiceStateChanged(take, state),
        onMaxDuration: onMaxDuration,
        use: (asset) async {
          // A take that lost the route or the account is discarded here: the
          // asset is never handed to the control, so it can never be sent.
          if (!take.isCurrent()) return;
          take.deliver(asset);
          // Holds the vault owner until the queue write settles, exactly as a
          // picked file draft does.
          await release.future;
        },
      );
    } catch (error, stackTrace) {
      _recorderPort.mediaOwnerBusy = error is OwnedFileLockBusy;
      final reason = !take.isCurrent()
          ? ComposerVoiceStartReason.ownerStale
          : error is LocalDataWorkAdmissionException ||
                error is OwnedFileLockBusy
          ? ComposerVoiceStartReason.vaultAdmissionClosed
          : ComposerVoiceStartReason.nativeStartFailed;
      if (take.started.isCompleted) {
        if (take.hasStarted) {
          _recordingObserver.stopFailed(
            ComposerRecordingPhase.stopping,
            error: error,
            stackTrace: stackTrace,
          );
        } else {
          _recordingObserver.startFailed(
            ComposerRecordingPhase.starting,
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
      // The control owns the single pre-start report, including the error.
      take.refuse(
        reason,
        error: reason == ComposerVoiceStartReason.vaultAdmissionClosed
            ? null
            : error,
        stackTrace: stackTrace,
      );
      if (mounted && take.isCurrent() && take.hasStarted) {
        _voiceFeedbackShown = true;
        AppFeedback.error(
          context,
          AppLocalizations.of(context)!.hermesMediaFailed,
        );
      }
    } finally {
      take.settle();
      _recorderPort.forget(take);
      _recorderPort.emitNativeState(ComposerRecorderNativeState.idle);
      // record() has joined native release and every vault/queue hold.
      // Amplitude is only UI data: its late cleanup must not keep the mic
      // blocked or reset a newer take's waveform.
      if (identical(_voiceTake, take)) {
        if (!release.isCompleted) release.complete();
        _draftReleased = null;
        _activeRecorder = null;
        _voiceTake = null;
        if (mounted) _amplitude.value = 0;
      }
      _finishMediaOwner(take.owner);
      if (!take.finished.isCompleted) take.finished.complete();
      try {
        await amplitude?.cancel();
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.chatRecordingSubscriptionCleanupDegraded,
          fields: {
            'surface': LogValue.token('hermes'),
            'reason': LogValue.token('cleanup_pending'),
          },
          error: error,
          stackTrace: stackTrace,
          localErrorDetail: false,
        );
      }
    }
  }

  Future<void> _watchVoiceSettlement(_HermesVoiceTake take) async {
    final answered = await boundedOr<bool>(
      take.started.future.then((_) => true),
      fallback: false,
      within: InteractionBudgets.storage,
      onFailure: LogEvents.chatRecordingSettlementTimedOut,
      fields: {
        'surface': LogValue.token('hermes'),
        'phase': LogValue.token('starting'),
      },
    );
    // One stall report per take. A deadline never releases native/vault work.
    if (!answered) return;
    // A healthy user hold may last 60 seconds; only joining work has a budget.
    await take.finishing.future;
    await boundedOr<void>(
      take.finished.future,
      fallback: null,
      within: InteractionBudgets.storage,
      onFailure: LogEvents.chatRecordingSettlementTimedOut,
      fields: {
        'surface': LogValue.token('hermes'),
        'phase': LogValue.token('finishing'),
      },
    );
  }

  void _voiceStateChanged(_HermesVoiceTake take, HermesVoiceState state) {
    AppLogger.instance.event(
      LogEvents.chatRecordingStateTrace,
      fields: {
        'surface': LogValue.token('hermes'),
        'phase': LogValue.name(state),
        'current': LogValue.flag(take.isCurrent()),
      },
    );
    if (!take.isCurrent()) return;
    switch (state) {
      case HermesVoiceState.recording:
        take.begin();
        _recorderPort.emitNativeState(ComposerRecorderNativeState.recording);
      case HermesVoiceState.noSpeech:
        take.finishRequested();
        take.owner.cleanupPending = true;
        _voiceFeedbackShown = true;
        AppFeedback.warning(
          context,
          AppLocalizations.of(context)!.noSpeechDetected,
          placement: ToastPlacement.aboveComposer,
        );
      case HermesVoiceState.permissionDenied:
      case HermesVoiceState.interrupted:
        // Before capture began this is a refused start; after it, the shared
        // control's native-state seam reports and resets it. Either way the
        // control raises exactly one message.
        if (!take.started.isCompleted) {
          take.refuse(
            state == HermesVoiceState.permissionDenied
                ? ComposerVoiceStartReason.permissionDenied
                : ComposerVoiceStartReason.nativeStartFailed,
          );
        } else {
          take.finishRequested();
          take.owner.cleanupPending = true;
          _recorderPort.emitNativeState(ComposerRecorderNativeState.idle);
        }
      case HermesVoiceState.idle:
        take.finishRequested();
        take.owner.cleanupPending = true;
      case HermesVoiceState.importing:
        take.finishRequested();
      case HermesVoiceState.starting:
        break;
    }
  }

  /// Discards [take] and removes its temporary data.
  void cancelVoiceTake(
    _HermesVoiceTake take, {
    ComposerVoiceStartReason reason = ComposerVoiceStartReason.ownerStale,
  }) {
    if (take.epoch != _mediaEpoch) return;
    _cancelMedia(reason: reason);
    if (mounted) setState(() {});
  }

  /// Delivers a released hold. A stopped take is sent immediately; there is no
  /// intermediate draft for the user to confirm.
  void _handleRecordingCompleted(HermesStoredMedia? asset) {
    if (asset == null) {
      if (mounted && !_voiceFeedbackShown) {
        AppFeedback.warning(
          context,
          AppLocalizations.of(context)!.voiceRecordingInterrupted,
          placement: ToastPlacement.aboveComposer,
        );
      }
      _releaseVoiceTake();
      return;
    }
    // Delivery and the control's stop continuation are separate microtasks.
    // A boundary change between them must not queue an old account's asset.
    if (_voiceTake?.isCurrent() != true) {
      _releaseVoiceTake();
      return;
    }
    unawaited(_sendVoiceAsset(asset));
  }

  Future<void> _sendVoiceAsset(HermesStoredMedia asset) async {
    final take = _voiceTake;
    var accepted = false;
    try {
      // The same ownership, route and staleness guards a picked media draft
      // goes through; a voice message simply never carries a caption.
      accepted = await _sendMediaDraft(asset, caption: '');
    } finally {
      _releaseVoiceTake();
    }
    // A first voice message creates the saved chat just like a picked file.
    // Join native/vault release before navigation can retire this composer.
    if (take != null) await take.finished.future;
    if (accepted && mounted && take?.isCurrent() == true) {
      widget.onMediaBatchSettled?.call();
    }
  }

  /// Releases the vault hold a delivered take is still blocking on.
  ///
  /// [_sendMediaDraft] already does this for an accepted send; this covers the
  /// paths where it declined to run at all, which would otherwise strand the
  /// plaintext temporary file for the life of the composer.
  void _releaseVoiceTake() {
    if (_sendingMedia) return;
    final release = _draftReleased;
    if (release != null && !release.isCompleted) {
      _voiceTake?.owner.cleanupPending = true;
      release.complete();
      if (mounted) setState(() {});
    }
  }

  /// Observe queue settlement without changing the composer's ownership rules.
  Future<void> _observeMediaSend(
    Future<void> Function() send, {
    required bool voice,
  }) async {
    final operation = voice ? 'send_voice' : 'send_media';
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.uiHermesChatActionStarted,
      releaseVisible: true,
      fields: {'operation': LogValue.token(operation)},
    );
    try {
      await send();
      AppLogger.instance.event(
        LogEvents.uiHermesChatActionOk,
        releaseVisible: true,
        fields: {
          'operation': LogValue.token(operation),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
    } catch (error) {
      AppLogger.instance.event(
        asyncFailureIsTimeout(error)
            ? LogEvents.uiHermesChatActionTimedOut
            : LogEvents.uiHermesChatActionFailed,
        releaseVisible: true,
        fields: {
          ...asyncFailureFields(
            error,
            source: 'hermes_chat_input_media',
            operation: operation,
            category: 'chat',
          ),
          ..._hermesSendFailureFields(error),
          'operation': LogValue.token(operation),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      if (!asyncFailureIsTimeout(error)) {
        AppLogger.instance.event(
          LogEvents.chatSendMessageFailed,
          fields: _hermesSendFailureFields(error),
        );
      }
      rethrow;
    }
  }

  /// Queues one released hold-to-record take.
  ///
  /// The take never becomes a draft, so it keeps its own hold
  /// ([_draftReleased]) rather than a tray entry's, but it runs exactly the
  /// ownership, route and staleness guards a staged file does.
  Future<bool> _sendMediaDraft(
    HermesStoredMedia asset, {
    String? caption,
  }) async {
    final send = widget.onSendMedia;
    if (send == null || _sending || !widget.enabled) return false;
    if (!_withinUploadLimit(asset)) {
      AppFeedback.warning(
        context,
        AppLocalizations.of(context)!.projectFilesSkipped,
        placement: ToastPlacement.aboveComposer,
      );
      return false;
    }
    final epoch = _mediaEpoch;
    final account = _accountIdentity;
    final uiOwner = _uiOwner;
    if (!_ownsUi(account, uiOwner)) return false;
    final owner = _HermesMediaOwner(_HermesMediaWork.send);
    final release = _draftReleased;
    final captionText = caption ?? _controller.text.trim();
    final revision = _composerRevision;
    var accepted = false;
    setState(() {
      _sending = true;
      _mediaOwners.add(owner);
    });
    try {
      await _observeMediaSend(() => send(asset, captionText), voice: true);
      accepted = true;
      if (mounted && epoch == _mediaEpoch && revision == _composerRevision) {
        _controller.clear();
      }
      // log-hygiene: ignore _observeMediaSend logs the queue failure above.
    } catch (error) {
      if (mounted && epoch == _mediaEpoch) _showSendFailure(error);
    } finally {
      _finishMediaOwner(owner);
      if (accepted || !mounted || epoch != _mediaEpoch) {
        if (release != null && !release.isCompleted) release.complete();
      }
      if (mounted &&
          _accountIdentity == account &&
          identical(_uiOwner, uiOwner)) {
        setState(() => _sending = false);
      }
    }
    return accepted;
  }

  /// Stages files from the picker, appending to whatever is already there.
  ///
  /// Every file is judged on its own: the ones that import become drafts, and
  /// the rest are counted so a single message can report them. A file the
  /// composer refuses (a duplicate, or one past the cap) is never made a
  /// draft, so returning from [use] hands it straight back to the vault.
  Future<void> _chooseFile() => _chooseFiles();

  Future<void> _chooseFiles({List<String>? paths}) async {
    final picker = widget.mediaPicker;
    final operation = paths == null ? 'pick' : 'drop';
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.uiHermesAttachmentStarted,
      releaseVisible: true,
      fields: {'operation': LogValue.token(operation)},
    );
    if (picker == null ||
        !_mayStartMedia ||
        !_ownsUi(_accountIdentity, _uiOwner) ||
        (paths != null && picker is! HermesMediaDropPort)) {
      AppLogger.instance.event(
        LogEvents.uiHermesAttachmentBlocked,
        releaseVisible: true,
        fields: {
          'operation': LogValue.token(operation),
          'reason': LogValue.token('admission_closed'),
          'errorRuntimeType': LogValue.errorType(
            const HermesMediaUnavailableException(),
          ),
          'errorCode': LogValue.errorCode(
            AppErrorCode.attachmentMetadataInvalid,
          ),
        },
      );
      return;
    }
    // Deliberately not a new epoch: appending must not invalidate the drafts
    // already staged. Only a cancellation, a scope change or a route change
    // moves the epoch, and that is what makes this pick stale.
    final epoch = _mediaEpoch;
    final account = _accountIdentity;
    final owner = _uiOwner;
    bool current() =>
        mounted && epoch == _mediaEpoch && _ownsUi(account, owner);
    final mediaOwner = _HermesMediaOwner(_HermesMediaWork.picker);
    setState(() => _mediaOwners.add(mediaOwner));
    var refused = 0;
    var staged = 0;
    var reported = false;

    Future<void> use(HermesStoredMedia asset) async {
      if (!current()) return;
      if (!_withinUploadLimit(asset)) {
        refused++;
        return;
      }
      final release = Completer<void>();
      final draft = _HermesMediaDraft(asset: asset, release: release);
      if (_drafts.length >= hermesMediaDraftsMaximum ||
          _drafts.any((staged) => staged.id == draft.id)) {
        // Over the cap or already staged: report it and let the vault have it
        // back. Returning completes the picker's hold for this file.
        refused++;
        AppLogger.instance.event(
          LogEvents.uiHermesAttachmentBlocked,
          releaseVisible: true,
          fields: {
            'operation': LogValue.token(operation),
            'reason': LogValue.token(
              _drafts.length >= hermesMediaDraftsMaximum
                  ? 'draft_limit'
                  : 'duplicate',
            ),
            'errorRuntimeType': LogValue.errorType(
              const FormatException('draft_refused'),
            ),
            'errorCode': LogValue.errorCode(
              AppErrorCode.attachmentMetadataInvalid,
            ),
          },
        );
        return;
      }
      staged++;
      setState(() {
        _attachmentsChanged();
        _drafts.add(draft);
      });
      unawaited(_loadThumbnail(draft));
      await release.future;
    }

    void cancel() {
      if (epoch == _mediaEpoch) {
        _cancelMedia();
        if (mounted) setState(() {});
      }
    }

    void settleSelection(int rejected) {
      if (reported) return;
      reported = true;
      AppLogger.instance.event(
        rejected > 0
            ? LogEvents.uiHermesAttachmentBlocked
            : staged > 0
            ? LogEvents.uiHermesAttachmentOk
            : LogEvents.uiHermesAttachmentCancelled,
        releaseVisible: true,
        fields: {
          'operation': LogValue.token(operation),
          'acceptedCount': LogValue.count(staged),
          'rejectedCount': LogValue.count(rejected),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          if (rejected > 0) ...{
            'reason': LogValue.token('files_skipped'),
            'errorRuntimeType': LogValue.errorType(
              const FormatException('selection_refused'),
            ),
            'errorCode': LogValue.errorCode(
              AppErrorCode.attachmentMetadataInvalid,
            ),
          },
          if (staged == 0 && rejected == 0)
            'reason': LogValue.token(
              current() ? 'user_cancelled' : 'owner_stale',
            ),
        },
      );
      _finishMediaOwner(mediaOwner);
      if (!mounted) return;
      if (rejected > 0 && current()) {
        // One message for every refusal in the round, never one per file.
        AppFeedback.warning(
          context,
          AppLocalizations.of(context)!.projectFilesSkipped,
          placement: ToastPlacement.aboveComposer,
        );
      }
    }

    try {
      if (paths == null) {
        await picker.pick(
          isCurrent: current,
          onCancel: cancel,
          use: use,
          onReport: (report) => settleSelection(report.rejected + refused),
        );
      } else {
        await (picker as HermesMediaDropPort).drop(
          paths: paths,
          isCurrent: current,
          onCancel: cancel,
          use: use,
          onReport: (report) => settleSelection(report.rejected + refused),
        );
      }
    } catch (error) {
      reported = true;
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.uiHermesAttachmentTimedOut
            : LogEvents.uiHermesAttachmentFailed,
        releaseVisible: true,
        fields: {
          ...asyncFailureFields(
            error,
            source: 'hermes_composer',
            operation: operation,
            category: 'storage',
          ),
          'operation': LogValue.token(operation),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      if (error is OwnedFileLockBusy) {
        AppLogger.instance.event(
          LogEvents.storageHermesMediaDegraded,
          fields: {
            'stage': LogValue.token('import'),
            'reason': LogValue.token('media_owner_busy'),
          },
        );
      }
      if (mounted && current()) {
        AppFeedback.error(
          context,
          error is OwnedFileLockBusy
              ? AppLocalizations.of(
                  context,
                )!.agentMediaOwnerBusy(AgentIdentityScope.nameOf(context))
              : AppLocalizations.of(context)!.hermesMediaFailed,
        );
      }
    } finally {
      // The report normally clears this the moment selection ends; a picker
      // that threw before reporting must not leave the attach button dead.
      if (!reported) settleSelection(refused);
      if (_mediaOwners.contains(mediaOwner)) _finishMediaOwner(mediaOwner);
    }
  }

  /// Decodes one picture draft's thumbnail, bounded to the tile it fills.
  ///
  /// The bytes come back through the vault's off-isolate verified read, so a
  /// 25 MiB picture never blocks a frame and never lands on disk as plaintext.
  Future<void> _loadThumbnail(_HermesMediaDraft draft) async {
    final picker = widget.mediaPicker;
    if (picker == null ||
        draft.thumbnailRequested ||
        draft.asset.kind != HermesMediaKind.image) {
      return;
    }
    draft.thumbnailRequested = true;
    final epoch = _mediaEpoch;
    final ratio = MediaQuery.devicePixelRatioOf(context);
    try {
      final bytes = await picker.readDraftBytes(draft.asset.version);
      // The picker is rebuilt whenever the vault it holds is replaced, so a
      // vault swap fails this check and the tile keeps its kind icon.
      if (!mounted ||
          epoch != _mediaEpoch ||
          !identical(widget.mediaPicker, picker) ||
          !_drafts.contains(draft)) {
        return;
      }
      setState(() {
        // Bounds the decoded bitmap to the painted tile; `bytes` itself is
        // dropped with the provider when the draft is settled.
        draft.thumbnail = ResizeImage(
          MemoryImage(bytes),
          width: (mediaDraftTileExtent * ratio).round(),
          allowUpscaling: false,
        );
      });
    } catch (error, stackTrace) {
      // Quiet on purpose: a preview that cannot be produced is a kind icon,
      // not a message over the composer. Ids and counts only.
      AppLogger.instance.event(
        LogEvents.storageHermesMediaDegraded,
        fields: {
          'surface': LogValue.token('hermes_draft_thumbnail'),
          'drafts': LogValue.count(_drafts.length),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Removes one staged attachment and hands its file back to the vault.
  void _removeDraft(String id) {
    final index = _drafts.indexWhere((draft) => draft.id == id);
    if (index < 0) return;
    final draft = _drafts[index];
    if (draft.sending) return;
    setState(() {
      _attachmentsChanged();
      _drafts.removeAt(index);
    });
    draft.settle();
  }

  /// Queues the staged attachments as one message each, in pick order.
  ///
  /// The wire carries a single file per message, so a batch is N messages and
  /// the composer's text is the caption of the first one only. Each item runs
  /// the same ownership, route and staleness guards a single draft did, and
  /// the first failure stops the batch: what was queued stays sent, what was
  /// not stays staged.
  Future<bool> _sendMediaBatch() async {
    final send = widget.onSendMedia;
    if (send == null || _sending || !widget.enabled || _drafts.isEmpty) {
      return false;
    }
    final epoch = _mediaEpoch;
    final revision = _composerRevision;
    final account = _accountIdentity;
    final owner = _uiOwner;
    final caption = _controller.text.trim();
    final batch = List<_HermesMediaDraft>.of(_drafts);
    var queued = 0;
    final mediaOwner = _HermesMediaOwner(_HermesMediaWork.send);
    setState(() {
      _sending = true;
      _mediaOwners.add(mediaOwner);
    });
    try {
      for (final draft in batch) {
        if (!mounted || epoch != _mediaEpoch || !_ownsUi(account, owner)) break;
        if (!_withinUploadLimit(draft.asset)) {
          AppFeedback.warning(
            context,
            AppLocalizations.of(context)!.projectFilesSkipped,
            placement: ToastPlacement.aboveComposer,
          );
          break;
        }
        draft.sending = true;
        try {
          // Awaited one at a time: the queue write is what fixes the order the
          // recipient sees, so the next item cannot start before it settles.
          await _observeMediaSend(
            () => send(draft.asset, queued == 0 ? caption : ''),
            voice: false,
          );
          // log-hygiene: ignore _observeMediaSend logs the queue failure above.
        } catch (error) {
          draft.sending = false;
          if (mounted && epoch == _mediaEpoch) {
            _showSendFailure(error);
          } else {
            // Nothing is left to hold this file: the composer moved on.
            draft.settle();
          }
          break;
        }
        queued++;
        final staged = _drafts.remove(draft);
        draft.sending = false;
        draft.settle();
        if (queued == 1 &&
            mounted &&
            epoch == _mediaEpoch &&
            revision == _composerRevision) {
          // Only the first message carried the text.
          _controller.clear();
        }
        if (mounted && staged) setState(() {});
      }
    } finally {
      _finishMediaOwner(mediaOwner);
      if (mounted &&
          _accountIdentity == account &&
          identical(_uiOwner, owner)) {
        setState(() => _sending = false);
      }
    }
    return queued == batch.length;
  }

  /// The strip of staged attachments above the text field.
  Widget _buildMediaDrafts(BuildContext context, AppLocalizations l10n) =>
      MediaDraftTray(
        // While a batch is being queued the strip stays visible but inert.
        enabled: !_sending,
        onRemove: _removeDraft,
        drafts: [
          for (final draft in _drafts)
            MediaDraftTile(
              id: draft.id,
              onImageError: (error, stack) {
                AppLogger.instance.event(
                  LogEvents.uiImageRenderDegraded,
                  fields: {
                    'entityKind': LogValue.token('media_draft_tray'),
                    'errorRuntimeType': LogValue.errorType(error),
                    'errorCode': LogValue.errorCode(
                      AppErrorCode.imageRenderFailed,
                    ),
                  },
                  error: error,
                );
              },
              label: draft.asset.displayName,
              sizeBytes: draft.asset.size,
              kindIcon: _kindIcon(draft.asset.kind),
              thumbnail: draft.thumbnail,
            ),
        ],
      );

  IconData _kindIcon(HermesMediaKind kind) => switch (kind) {
    HermesMediaKind.image => AppIcons.image,
    HermesMediaKind.video => AppIcons.video,
    HermesMediaKind.audio || HermesMediaKind.voice => AppIcons.volumeUp,
    HermesMediaKind.document => AppIcons.insertDriveFile,
  };
}

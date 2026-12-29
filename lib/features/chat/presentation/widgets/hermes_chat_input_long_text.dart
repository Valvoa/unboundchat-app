// SPDX-License-Identifier: MIT
part of 'hermes_chat_input.dart';

/// Stable failure evidence survives release obfuscation without user content.
Map<String, LogValue> _hermesSendFailureFields(Object error) => {
  ...failureReasonFields(error, fallbackCode: AppErrorCode.chatSendFailed),
  if (error is HermesMessengerException) 'reason': LogValue.name(error.reason),
};

/// Converts oversized text through the picked-file vault and batch lifetimes.
mixin _HermesComposerLongText on State<HermesChatInput>, _HermesComposerMedia {
  Future<HermesSendSettlement> _observeTextSend(
    Future<void> Function() send,
  ) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.uiHermesChatActionStarted,
      releaseVisible: true,
      fields: {'operation': LogValue.token('send')},
    );
    try {
      await send();
      AppLogger.instance.event(
        LogEvents.uiHermesChatActionOk,
        releaseVisible: true,
        fields: {
          'operation': LogValue.token('send'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return const HermesSendSettlement.accepted();
    } catch (error) {
      AppLogger.instance.event(
        asyncFailureIsTimeout(error)
            ? LogEvents.uiHermesChatActionTimedOut
            : LogEvents.chatSendMessageFailed,
        releaseVisible: true,
        fields: {
          ..._hermesSendFailureFields(error),
          'operation': LogValue.token('send'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'timedOut': LogValue.flag(asyncFailureIsTimeout(error)),
        },
      );
      return HermesSendSettlement.failed(error);
    }
  }

  Future<void> _sendLongText(String text) async {
    final picker = widget.mediaPicker;
    final bytes = utf8.encode(text);
    final count = text.runes.length;
    final maximum = AgentIdentityScope.profileOf(context).maxUploadBytes;
    if (picker == null ||
        widget.onSendMedia == null ||
        !_mayStartMedia ||
        bytes.length > hermesMediaMaximumBytes ||
        (maximum != null && bytes.length > maximum)) {
      AppLogger.instance.event(
        LogEvents.uiHermesChatActionFailed,
        releaseVisible: true,
        fields: {
          'operation': LogValue.token('send'),
          'reason': LogValue.token('text_too_long'),
          'chars': LogValue.count(count),
          'errorCode': LogValue.errorCode(AppErrorCode.hermesSendRefused),
          'errorRuntimeType': LogValue.errorType(
            const HermesMessengerException(HermesMessengerFailure.invalidText),
          ),
        },
      );
      AppFeedback.show(
        context,
        level: FeedbackLevel.error,
        message: AppLocalizations.of(
          context,
        )!.hermesMessageTooLong(count, hermesMaximumTextCharacters),
        placement: ToastPlacement.aboveComposer,
      );
      return;
    }
    final epoch = _mediaEpoch;
    final revision = _composerRevision;
    final interaction = widget.interactionRevision;
    final account = _accountIdentity;
    final uiOwner = _uiOwner;
    bool current() =>
        mounted &&
        epoch == _mediaEpoch &&
        widget.enabled &&
        identical(widget.mediaPicker, picker) &&
        _ownsUi(account, uiOwner);
    if (!current()) return;
    final owner = _HermesMediaOwner(_HermesMediaWork.picker);
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.uiHermesChatActionStarted,
      releaseVisible: true,
      fields: {
        'operation': LogValue.token('send_long_text'),
        'chars': LogValue.count(count),
      },
    );
    setState(() => _mediaOwners.add(owner));
    var accepted = false;
    try {
      await picker.importBytesAndUse(
        bytes: bytes,
        name: 'message.txt',
        mimeType: 'text/plain',
        kind: HermesMediaKind.document,
        isCurrent: current,
        onCancel: () {
          if (current()) {
            _cancelMedia();
            if (mounted) setState(() {});
          }
        },
        use: (asset) async {
          // The import may finish after typing, a reply change or navigation.
          // Only the exact captured intent may clear text or start a batch.
          if (!current() ||
              revision != _composerRevision ||
              interaction != widget.interactionRevision ||
              _controller.text.trim() != text) {
            return;
          }
          final release = Completer<void>();
          final draft = _HermesMediaDraft(asset: asset, release: release);
          setState(() {
            _drafts.add(draft);
            _controller.clear();
          });
          // A failed batch remains retryable while its vault hold stays live.
          _finishMediaOwner(owner);
          accepted = await _sendMediaBatch();
          await release.future;
        },
      );
      if (accepted && mounted && current()) {
        AppLogger.instance.event(
          LogEvents.uiHermesChatActionOk,
          releaseVisible: true,
          fields: {
            'operation': LogValue.token('send_long_text'),
            'chars': LogValue.count(count),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
        AppFeedback.info(
          context,
          AppLocalizations.of(context)!.hermesLongTextSentAsFile,
          placement: ToastPlacement.aboveComposer,
        );
        widget.onMediaBatchSettled?.call();
      } else {
        AppLogger.instance.event(
          LogEvents.uiHermesChatActionCancelled,
          releaseVisible: true,
          fields: {
            'operation': LogValue.token('send_long_text'),
            'reason': LogValue.token('intent_changed_or_batch_stopped'),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
      }
    } catch (error) {
      AppLogger.instance.event(
        asyncFailureIsTimeout(error)
            ? LogEvents.uiHermesChatActionTimedOut
            : LogEvents.chatSendMessageFailed,
        releaseVisible: true,
        fields: {
          ..._hermesSendFailureFields(error),
          'operation': LogValue.token('send_long_text'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      if (current()) _showSendFailure(error);
    } finally {
      _finishMediaOwner(owner);
    }
  }
}

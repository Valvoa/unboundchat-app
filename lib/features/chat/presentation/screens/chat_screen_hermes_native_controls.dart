// SPDX-License-Identifier: MIT
part of 'chat_screen.dart';

/// Shares a typed Stop between surfaces for the lifetime of its request.
final class _HermesStopSubmission {
  _HermesStopSubmission(this.route);

  final HermesInteractiveMessengerRoute route;
  _HermesStopMenuAdmission? _menu;
  Future<HermesLiveStopResult>? _operation;

  bool get isPending => _menu != null || _operation != null;

  _HermesStopMenuAdmission? beginMenu() {
    if (_menu != null) return null;
    return _menu = _HermesStopMenuAdmission(_operation);
  }

  void endMenu(_HermesStopMenuAdmission menu) {
    if (identical(_menu, menu)) _menu = null;
  }

  Future<HermesLiveStopResult> submit() {
    final operation = _operation ??= Future.sync(() => route.requestLiveStop())
        .whenComplete(() {
          _operation = null;
        });
    // A header tap already awaiting its address can join this request now.
    _menu?.operation ??= operation;
    return operation;
  }
}

/// Remembers the request this tap overlapped while checking its address.
final class _HermesStopMenuAdmission {
  _HermesStopMenuAdmission(this.operation);

  Future<HermesLiveStopResult>? operation;
}

/// Native command dialogs retain their own exact route and account owner.
extension _HermesNativeControlActions on _HermesChatScreenState {
  void _bindNativeControlCallbacks(
    Object uiOwner,
    HermesChatScope scope,
    HermesInteractiveMessengerRoute route,
  ) {
    _nativeControlCallback = (control) {
      if (!_isCurrentScope(uiOwner, scope)) return;
      unawaited(_openNativeControl(control));
    };
    _menuStopCallback = () {
      if (!_isCurrentScope(uiOwner, scope) ||
          !identical(route, _interactiveRoute)) {
        return;
      }
      unawaited(_openNativeControl(HermesNativeControl.stop));
    };
  }

  _HermesStopSubmission _stopSubmissionFor(
    HermesInteractiveMessengerRoute route,
  ) {
    final pending = _stopSubmission;
    if (pending != null &&
        pending.isPending &&
        identical(pending.route, route)) {
      return pending;
    }
    return _stopSubmission = _HermesStopSubmission(route);
  }

  ({_HermesStopSubmission submission, _HermesStopMenuAdmission menu})?
  _reserveHeaderStop(Object uiOwner, HermesInteractiveMessengerRoute route) {
    if (identical(_headerStopReservation?.uiOwner, uiOwner)) return null;
    final submission = _stopSubmissionFor(route);
    final menu = submission.beginMenu();
    if (menu == null) return null;
    _headerStopReservation = (uiOwner: uiOwner, menu: menu);
    return (submission: submission, menu: menu);
  }

  void _releaseHeaderStop(
    _HermesStopSubmission submission,
    _HermesStopMenuAdmission menu,
  ) {
    submission.endMenu(menu);
    if (identical(_headerStopReservation?.menu, menu)) {
      _headerStopReservation = null;
    }
  }

  Future<void> _openNativeControl(HermesNativeControl control) async {
    final uiOwner = _interactionScope;
    final owner = _hermesScope;
    final isStop = control == HermesNativeControl.stop;
    if (!_isCurrentScope(uiOwner, owner)) return;
    if (!isStop && _nativeControlsOpen) return;
    final stopRoute = _interactiveRoute;
    final admission = isStop ? _reserveHeaderStop(uiOwner, stopRoute) : null;
    final menu = admission?.menu;
    if (isStop && menu == null) return;
    if (!isStop) _nativeControlsOpen = true;
    try {
      final repository = ref.read(hermesNativeControlsRepositoryProvider);
      final conversationId = widget.conversationId;
      bool ownsControl() =>
          _ownsStateLifetime(uiOwner, owner) &&
          _isAppInteractionVisible &&
          widget.conversationId == conversationId &&
          identical(
            ref.read(hermesNativeControlsRepositoryProvider),
            repository,
          );
      bool ownsMenuStop() =>
          ownsControl() && identical(stopRoute, _interactiveRoute);

      final addressProvider = hermesNativeConversationAddressProvider(
        conversationId,
      );
      final cachedAddress = ref.read(addressProvider).asData?.value;
      final refresh = cachedAddress == null && isStop && repository != null
          ? refreshHermesNativeStopAddress(ref, repository, conversationId)
          : null;
      final address = refresh == null ? cachedAddress : await refresh.address;
      if (!mounted) return;
      if (isStop &&
          (!ownsMenuStop() || ModalRoute.of(context)?.isCurrent != true)) {
        return;
      }
      if (repository == null ||
          address == null ||
          !isStop && !_delivery.canQueue) {
        _showNativeControlUnavailable(
          conversationId,
          operationId: refresh?.operationId,
        );
        return;
      }
      final capabilities = ref
          .read(agentProfileProvider(address.gatewayId))
          .capabilities;
      final offered = switch (control) {
        HermesNativeControl.branchHere => capabilities.branch,
        HermesNativeControl.rollbackList => capabilities.rollback,
        HermesNativeControl.modelOverride => capabilities.modelSwitch,
        _ => true,
      };
      if (!offered) {
        AppLogger.instance.event(
          LogEvents.chatHermesSendBlocked,
          fields: {'reason': LogValue.token('agent_capability_withheld')},
        );
        return;
      }
      final container = ProviderScope.containerOf(context, listen: false);

      HermesNativeControlsController createController(
        BuildContext actionContext,
        bool Function() current,
      ) => HermesNativeControlsController(
        localConversationId: conversationId,
        address: address,
        repository: repository,
        isCurrent: current,
        requestStop: menu == null
            ? stopRoute.requestLiveStop
            : () => menu.operation ??= admission!.submission.submit(),
        watchDelivery: () =>
            owner.messengerRepository.watchConversationDelivery(conversationId),
        queueText: (text) async {
          if (!current() || !_delivery.canQueue) {
            throw const HermesMessengerException(
              HermesMessengerFailure.gatewayEpochMismatch,
            );
          }
          final transfer = await admitHermesSend(
            actionContext,
            container,
            conversationId,
            callerIsCurrent: current,
            callerOwnsLifetime: () =>
                _ownsStateLifetime(uiOwner, owner) && _isAppInteractionVisible,
          );
          if (transfer == null || !current()) {
            throw const HermesMessengerException(
              HermesMessengerFailure.gatewayEpochMismatch,
            );
          }
          return transfer.queue(
            () => owner.messengerRepository.queueText(
              conversationId: conversationId,
              text: text,
            ),
          );
        },
      );

      if (admission != null) {
        final controller = createController(context, ownsMenuStop);
        await _submitMenuStop(controller);
        return;
      }

      HermesNativeControlsController? controller;
      await showAppDialog<void>(
        context: context,
        builder: (dialogContext) {
          controller ??= createController(
            dialogContext,
            () =>
                dialogContext.mounted &&
                ModalRoute.of(dialogContext)?.isCurrent == true &&
                ownsControl(),
          );
          final profile = ref.read(agentProfileProvider(address.gatewayId));
          return AgentIdentityScope(
            profile: profile,
            name:
                ref.read(agentDisplayNamesProvider)[address.gatewayId] ??
                profile.label,
            child: HermesNativeControlDialog(
              controller: controller!,
              control: control,
              initialName: widget.title,
            ),
          );
        },
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.uiActionFailed,
        fields: {
          'operation': LogValue.token('agent_native_control'),
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentSelectionUnavailable,
          ),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      if (!mounted) return;
      if (_isCurrentScope(uiOwner, owner)) {
        AppFeedback.error(
          context,
          AppLocalizations.of(context)!.hermesControlUnconfirmed,
        );
      }
    } finally {
      if (menu != null) _releaseHeaderStop(admission!.submission, menu);
      if (!isStop) _nativeControlsOpen = false;
    }
  }

  void _showNativeControlUnavailable(int conversationId, {int? operationId}) {
    AppLogger.instance.event(
      LogEvents.uiActionFailed,
      fields: {
        'operation': LogValue.token('agent_native_control'),
        if (operationId != null) 'operationId': LogValue.count(operationId),
        'reason': LogValue.token('unavailable'),
        'errorRuntimeType': LogValue.errorType(
          StateError('native_control_unavailable'),
        ),
        'errorCode': LogValue.errorCode(AppErrorCode.agentSelectionUnavailable),
      },
    );
    final name = ref
        .read(hermesConversationEngineLabelProvider(conversationId))
        .value;
    final l10n = AppLocalizations.of(context)!;
    AppFeedback.error(
      context,
      l10n.agentProblemUnavailable(name ?? l10n.hermesAgents),
    );
  }

  Future<void> _submitMenuStop(
    HermesNativeControlsController controller,
  ) async {
    final result = await controller.stop().submit();
    if (!mounted) return;
    if (!controller.isCurrent || ModalRoute.of(context)?.isActive != true) {
      return;
    }
    AppFeedback.info(
      context,
      hermesNativeControlStateLabel(AppLocalizations.of(context)!, result),
    );
  }
}

/// Prompt answers share the same route and account fences as the controls.
extension _HermesPromptAnswers on _HermesChatScreenState {
  Future<HermesPromptAnswerActionResult> _answerPrompt(
    int promptLocalMessageId,
    String optionId,
    Object uiOwner,
    HermesChatScope scope,
    HermesInteractiveMessengerRoute route,
  ) {
    if (!_isCurrentScope(uiOwner, scope) ||
        !identical(route, _interactiveRoute) ||
        !route.ownsAuthority) {
      return Future.value(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.notAttempted,
          reason: 'route_owner_changed',
        ),
      );
    }
    return () async {
      final transfer = await admitHermesSend(
        context,
        ProviderScope.containerOf(context, listen: false),
        widget.conversationId,
        // The prompt card owns the visible refusal and keeps its retry action.
        showFailureFeedback: false,
        callerIsCurrent: () =>
            _isCurrentScope(uiOwner, scope) &&
            identical(route, _interactiveRoute) &&
            route.ownsAuthority,
        callerOwnsLifetime: () =>
            _ownsStateLifetime(uiOwner, scope) &&
            _isAppInteractionVisible &&
            identical(route, _interactiveRoute) &&
            route.ownsAuthority,
      );
      if (transfer == null) {
        return HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.notAttempted,
          reason: !_isCurrentScope(uiOwner, scope) || !route.ownsAuthority
              ? 'route_owner_changed'
              : 'admission_refused',
        );
      }
      try {
        return await transfer.dispatch(
          () => route.answerPrompt(
            promptLocalMessageId: promptLocalMessageId,
            optionId: optionId,
          ),
        );
        // log-hygiene: ignore The card terminal event reports result.error.
      } on HermesMessengerException catch (error) {
        return HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.notAttempted,
          reason: 'admission_refused',
          error: error,
        );
        // log-hygiene: ignore The card terminal event reports result.error.
      } on LocalDataWorkAdmissionException catch (error) {
        return HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.notAttempted,
          reason: 'admission_refused',
          error: error,
        );
      }
    }();
  }
}

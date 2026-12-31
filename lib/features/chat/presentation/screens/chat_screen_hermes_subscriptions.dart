// SPDX-License-Identifier: MIT
part of 'chat_screen.dart';

extension _HermesSubscriptionLifecycle on _HermesChatScreenState {
  // No `setState`: every caller either rebuilds already or is rebuilt by the
  // resubscribed stream's first emission, behind the same ownership guard.
  void _setTranscriptWindow(int? next) {
    if (_transcriptWindow == null) return;
    _transcriptWindow = next;
    if (_deliveryStreamError != null) {
      _retryRepositorySubscriptions();
      return;
    }
    _cancelTranscriptSubscription();
    _startTranscriptSubscription();
    if (_deliverySubscription == null) _startDeliverySubscription();
  }

  void _growTranscriptWindow() {
    final current = _transcriptWindow;
    if (current == null || _growingWindow) return;
    // Re-check the window fill against the same list the trigger measured:
    // a stale `hasMoreOlder` prop must not grow a window that is not full.
    if (_richMessages.length < current) return;
    _growingWindow = true;
    _setTranscriptWindow(current + hermesTranscriptWindowGrowth);
  }

  bool _ownsRepositoryOwner(HermesChatScope owner) =>
      mounted &&
      owner.identity == _hermesScope.identity &&
      identical(owner.messengerRepository, _hermesScope.messengerRepository) &&
      identical(owner.richRepository, _hermesScope.richRepository);

  void _cancelTranscriptSubscription() {
    _transcriptStreamScope = Object();
    final subscription = _richMessagesSubscription;
    _richMessagesSubscription = null;
    if (subscription != null) unawaited(subscription.cancel());
  }

  void _cancelRepositorySubscriptions() {
    _deliveryStreamScope = Object();
    final deliverySubscription = _deliverySubscription;
    _deliverySubscription = null;
    _cancelTranscriptSubscription();
    unawaited(deliverySubscription?.cancel());
  }

  void _startTransientStatusBinding() {
    final owner = _hermesScope;
    _transientStatusLease = HermesTransientStatusLease(
      scope: owner,
      conversationId: widget.conversationId,
      onStatus: (status) {
        if (mounted &&
            owner.identity == _hermesScope.identity &&
            identical(owner.richRepository, _hermesScope.richRepository) &&
            identical(
              owner.transientStatusStore,
              _hermesScope.transientStatusStore,
            ) &&
            identical(
              owner.statusLeaseCoordinator,
              _hermesScope.statusLeaseCoordinator,
            )) {
          if ((_transientStatus == null) != (status == null)) {
            AmbientMotion.wake(context);
          }
          _transientStatus = status;
          _transientStatusRevision.value++;
        }
      },
    );
  }

  void _releaseTransientStatusOwner() {
    final lease = _transientStatusLease;
    _transientStatusLease = null;
    lease?.close();
  }
}

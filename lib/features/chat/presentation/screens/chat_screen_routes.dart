// SPDX-License-Identifier: MIT
part of 'chat_screen.dart';

/// A new route's focus handoff, retained until focus succeeds or the user acts.
class NewChatAutofocus extends StatefulWidget {
  const NewChatAutofocus({
    super.key,
    required this.autofocus,
    required this.child,
  });

  final bool autofocus;
  final Widget child;

  static bool of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_NewChatAutofocusScope>()
          ?.autofocus ??
      false;

  @override
  State<NewChatAutofocus> createState() => _NewChatAutofocusState();
}

class _NewChatAutofocusState extends State<NewChatAutofocus> {
  late bool _pending = widget.autofocus;

  late final FocusNode? _openingFocus;

  @override
  void initState() {
    super.initState();
    _openingFocus = FocusManager.instance.primaryFocus;
    FocusManager.instance.addListener(_focusChanged);
    if (_pending) _report('pending');
  }

  void _report(String phase) {
    AppLogger.instance.event(
      LogEvents.uiNavigationLifecycleObserved,
      fields: {
        'operation': LogValue.token('onboarding_composer_autofocus'),
        'phase': LogValue.token(phase),
      },
    );
  }

  void _retire(String phase) {
    if (!mounted || !_pending) return;
    _report(phase);
    setState(() => _pending = false);
  }

  void _focusChanged() {
    if (!_pending) return;
    final focus = FocusManager.instance.primaryFocus;
    if (ModalRoute.of(context)?.isCurrent == false) {
      _retire('route_hidden');
    } else if (focus != null &&
        focus != _openingFocus &&
        focus is! FocusScopeNode) {
      // A real focus destination settles the handoff. Scope activation during
      // route entry does not: the model may still be loading then.
      final composer = focus.context
          ?.findAncestorWidgetOfExactType<ChatInput>();
      final editable = focus.context
          ?.findAncestorWidgetOfExactType<EditableText>();
      _retire(
        composer != null && editable?.focusNode == focus
            ? 'focused'
            : 'focus_elsewhere',
      );
    }
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_focusChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Depending on route state also retires a pending handoff if another route
    // covers this one without moving keyboard focus.
    if (_pending && ModalRoute.of(context)?.isCurrent == false) {
      _pending = false;
      _report('route_hidden');
    }
    return Listener(
      onPointerDown: (_) => _retire('pointer_elsewhere'),
      child: _NewChatAutofocusScope(autofocus: _pending, child: widget.child),
    );
  }
}

class _NewChatAutofocusScope extends InheritedWidget {
  const _NewChatAutofocusScope({required this.autofocus, required super.child});

  final bool autofocus;

  @override
  bool updateShouldNotify(_NewChatAutofocusScope oldWidget) =>
      autofocus != oldWidget.autofocus;
}

class _RestrictedConversationSurface extends StatelessWidget {
  const _RestrictedConversationSurface({
    required this.desktopEmbedded,
    this.failed = false,
  });

  final bool desktopEmbedded;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final topBar = _HermesTopBar(
      showAgentIdentity: false,
      title: failed ? l10n.chat : l10n.loading,
      onMenuPressed: desktopEmbedded ? null : () => Navigator.maybePop(context),
    );
    final body = Center(
      child: failed
          ? Text(l10n.failed)
          : const CircularProgressIndicator.adaptive(),
    );
    if (desktopEmbedded) {
      return Column(
        children: [
          SizedBox(height: 56, child: topBar),
          Expanded(
            child: ColoredBox(color: context.chroma.canvas, child: body),
          ),
        ],
      );
    }
    return Scaffold(
      backgroundColor: context.chroma.canvas,
      appBar: _HermesStandaloneTopBar(child: topBar),
      body: body,
    );
  }
}

class _HermesChatScreen extends ConsumerStatefulWidget {
  const _HermesChatScreen({
    super.key,
    required this.conversation,
    required this.desktopEmbedded,
    this.searchNavigationTarget,
  });

  final Conversation conversation;
  final bool desktopEmbedded;
  final SearchNavigationTarget? searchNavigationTarget;

  int get conversationId => conversation.id;
  String get title => conversation.title;

  @override
  ConsumerState<_HermesChatScreen> createState() => _HermesChatScreenState();
}

final class _HermesParentTarget {
  const _HermesParentTarget({
    required this.gatewayId,
    required this.channelId,
    required this.parentChannelId,
    required this.parentConversationId,
  });

  final String gatewayId;
  final String channelId;
  final String parentChannelId;
  final int? parentConversationId;

  @override
  bool operator ==(Object other) =>
      other is _HermesParentTarget &&
      gatewayId == other.gatewayId &&
      channelId == other.channelId &&
      parentChannelId == other.parentChannelId &&
      parentConversationId == other.parentConversationId;

  @override
  int get hashCode =>
      Object.hash(gatewayId, channelId, parentChannelId, parentConversationId);
}

_HermesParentTarget? _parentTarget(
  HermesCachedManagementTopology? topology,
  int conversationId,
) {
  if (topology == null) return null;
  for (final gateway in topology.gateways) {
    for (final channel in gateway.channels) {
      if (channel.localConversationId != conversationId ||
          channel.parent.kind != HermesCachedManagementParentKind.child ||
          channel.parent.remoteChannelId == null) {
        continue;
      }
      return _HermesParentTarget(
        gatewayId: gateway.gatewayId,
        channelId: channel.channelId,
        parentChannelId: channel.parent.remoteChannelId!,
        parentConversationId: channel.parent.localConversationId,
      );
    }
  }
  return null;
}

int? _qualifiedParentConversationId(
  HermesCachedManagementTopology? topology,
  _HermesParentTarget target,
) {
  if (topology == null || target.parentConversationId == null) return null;
  for (final gateway in topology.gateways) {
    if (gateway.gatewayId != target.gatewayId) continue;
    for (final channel in gateway.channels) {
      if (channel.gatewayId == target.gatewayId &&
          channel.channelId == target.parentChannelId &&
          channel.localConversationId == target.parentConversationId) {
        return channel.localConversationId;
      }
    }
  }
  return null;
}

final class _HermesDeferredSendNavigation {
  const _HermesDeferredSendNavigation({
    required this.uiOwner,
    required this.owner,
    required this.interactionRevision,
    required this.target,
  });

  final Object uiOwner;
  final HermesChatScope owner;
  final int interactionRevision;
  final SearchNavigationTarget target;
}

class _HermesStandaloneTopBar extends StatelessWidget
    implements PreferredSizeWidget {
  const _HermesStandaloneTopBar({required this.child});

  final Widget child;
  @override
  Size get preferredSize => const Size.fromHeight(56);

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.surface,
    child: SafeArea(bottom: false, child: SizedBox(height: 56, child: child)),
  );
}

class _HermesTopBar extends ConsumerWidget {
  const _HermesTopBar({
    required this.title,
    this.connected,
    this.connectionListenable,
    this.catchingUp = false,
    this.onMenuPressed,
    this.onSearchPressed,
    this.onControlSelected,
    this.onStop,
    this.onEnginePressed,
    this.engineLabel,
    this.gatewayId,
    this.conversationId,
    this.showAgentIdentity = true,
  });

  final String? gatewayId;
  final int? conversationId;
  final bool showAgentIdentity;
  final String title;
  final bool? connected;
  final ValueListenable<({bool? connected, bool catchingUp})>?
  connectionListenable;
  final bool catchingUp;
  final VoidCallback? onMenuPressed;
  final VoidCallback? onSearchPressed;
  final ValueChanged<HermesNativeControl>? onControlSelected;
  final VoidCallback? onStop;
  final VoidCallback? onEnginePressed;
  final String? engineLabel;

  @override
  Widget build(BuildContext context, WidgetRef ref) => AgentIdentityHost(
    gatewayId: gatewayId,
    conversationId: conversationId,
    child: HermesChatHeader(
      showAgentIdentity: showAgentIdentity,
      onOpenAgent: () => Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => HermesManagementScreen(initialGatewayId: gatewayId),
        ),
      ),
      title: title,
      modeLabel:
          gatewayId != null &&
              ref.watch(hermesHeaderModeProvider(gatewayId!)).mode == 'simple'
          ? AppLocalizations.of(context)!.hermesSimpleModeSheetTitle
          : null,
      privacyIndicator: gatewayId == null
          ? null
          : HermesTransportIndicator(
              key: ValueKey(conversationId),
              gatewayId: gatewayId,
              showNoticeAutomatically: true,
            ),
      networkOffline: ref.watch(networkStatusProvider) == NetworkStatus.offline,
      connected: connected,
      connectionListenable: connectionListenable,
      catchingUp: catchingUp,
      onBack: onMenuPressed,
      onSearch: onSearchPressed,
      onControlSelected: onControlSelected,
      onStop: onStop,
      onEnginePicker: onEnginePressed,
      engineLabel: engineLabel,
    ),
  );
}

class _HermesCatchUpOverlay extends StatelessWidget {
  const _HermesCatchUpOverlay({required this.connection, required this.child});

  final ValueListenable<({bool? connected, bool catchingUp})> connection;
  final Widget child;

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      Positioned.fill(child: child),
      // The catch-up line paints over the first two logical pixels of the body
      // instead of taking a row of its own: a reserved row would push the whole
      // chat down by two pixels forever, which the header-inset invariants in
      // `hermes_chat_insets_test.dart` deliberately forbid.
      Positioned(
        top: 0,
        left: 0,
        right: 0,
        child: ValueListenableBuilder<({bool? connected, bool catchingUp})>(
          valueListenable: connection,
          builder: (context, status, child) =>
              HermesCatchUpIndicator(catchingUp: status.catchingUp),
        ),
      ),
    ],
  );
}

class _LocalChatScreen extends ConsumerStatefulWidget {
  const _LocalChatScreen({
    super.key,
    this.conversationId,
    this.initialProjectId,
    this.scrollToMessageId,
    this.highlightSearchQuery,
    this.searchNavigationTarget,
    required this.desktopEmbedded,
    this.onConversationCreated,
  });

  final int? conversationId;
  final int? initialProjectId;
  final int? scrollToMessageId;
  final String? highlightSearchQuery;
  final SearchNavigationTarget? searchNavigationTarget;
  final bool desktopEmbedded;
  final ValueChanged<int>? onConversationCreated;

  @override
  ConsumerState<_LocalChatScreen> createState() => _ChatScreenState();
}

/// Read admission follows the open chat independently of identity loading.
Widget _savedAgentChatBody({
  required int conversationId,
  required String? gatewayId,
  required DateTime? readThrough,
  ConversationReadBoundary? readBoundary,
  required Widget child,
}) => _OpenConversationReadScope(
  conversationId: conversationId,
  admitted: readThrough != null,
  hermesReadThrough: readThrough,
  hermesReadBoundary: readBoundary,
  child: AgentIdentityHost(
    conversationId: conversationId,
    gatewayId: gatewayId,
    child: Column(
      children: [
        if (gatewayId != null) AgentModelAccessNotice(gatewayId: gatewayId),
        Expanded(child: child),
      ],
    ),
  ),
);

// SPDX-License-Identifier: MIT
part of 'text_bubble.dart';

/// Makes complex Markdown selectable on mobile without sacrificing link taps.
///
/// Flutter's SelectionArea currently competes with nested link recognizers.
/// Raw pointer tracking lets short, stationary taps open a link or citation
/// badge while a long press or drag remains owned by text selection.
class _SelectableMarkdown extends StatefulWidget {
  const _SelectableMarkdown({required this.builder, required this.onLinkTap});

  final Widget Function(_MarkdownTapTargets targets) builder;
  final ValueChanged<String> onLinkTap;

  @override
  State<_SelectableMarkdown> createState() => _SelectableMarkdownState();
}

class _SelectableMarkdownState extends State<_SelectableMarkdown> {
  final _targets = _MarkdownTapTargets();
  int? _activePointer;
  Offset? _pointerDownPosition;
  bool _pointerMoved = false;
  Timer? _longPressTimer;
  bool _longPressElapsed = false;

  void _handlePointerDown(PointerDownEvent event) {
    if (_activePointer != null || event.buttons == kSecondaryMouseButton) {
      return;
    }
    _activePointer = event.pointer;
    _pointerDownPosition = event.position;
    _pointerMoved = false;
    _longPressElapsed = false;
    _longPressTimer?.cancel();
    _longPressTimer = Timer(kLongPressTimeout, () {
      _longPressElapsed = true;
    });
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (event.pointer != _activePointer || _pointerDownPosition == null) return;
    final delta = event.position - _pointerDownPosition!;
    if (delta.distanceSquared > kTouchSlop * kTouchSlop) {
      _pointerMoved = true;
    }
  }

  void _handlePointerUp(PointerUpEvent event) {
    if (event.pointer != _activePointer) return;
    final isTap = !_pointerMoved && !_longPressElapsed;
    _resetPointer();
    if (!isTap) return;
    final url = _targets.urlAt(event.position);
    if (url == null) return;
    _targets._notePointerOpen();
    widget.onLinkTap(url);
  }

  void _resetPointer() {
    _activePointer = null;
    _pointerDownPosition = null;
    _pointerMoved = false;
    _longPressTimer?.cancel();
    _longPressTimer = null;
    _longPressElapsed = false;
  }

  @override
  void dispose() {
    _longPressTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _handlePointerDown,
      onPointerMove: _handlePointerMove,
      onPointerUp: _handlePointerUp,
      onPointerCancel: (_) => _resetPointer(),
      child: _AdaptiveSelectionArea(child: widget.builder(_targets)),
    );
  }
}

/// The links and citation badges mounted in one selectable Markdown body.
///
/// gpt_markdown keeps the spans it generated, link widgets included, until
/// its text changes. A registry rebuilt with the parent therefore emptied on
/// any rebuild with unchanged text, and taps fell through. Each target stays
/// registered for exactly as long as it is mounted instead.
class _MarkdownTapTargets {
  final Set<_MarkdownTapTargetState> _mounted = {};
  final _sincePointerOpen = Stopwatch();
  bool _pointerEchoPending = false;

  void _notePointerOpen() {
    _pointerEchoPending = true;
    _sincePointerOpen
      ..reset()
      ..start();
  }

  /// Whether a link-tap callback is the renderer's echo of a finger tap these
  /// targets already opened, and must not open it twice.
  ///
  /// The raw pointer handler runs before gesture recognizers see the same
  /// pointer-up, so the echo, when the recognizer wins at all, arrives right
  /// after. A screen reader's tap has no pointer and always opens.
  bool consumePointerEcho() {
    final echo =
        _pointerEchoPending && _sincePointerOpen.elapsed < _pointerEchoWindow;
    _pointerEchoPending = false;
    return echo;
  }

  String? urlAt(Offset globalPosition) {
    for (final target in _mounted) {
      final box = target.context.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) continue;
      final local = box.globalToLocal(globalPosition);
      if ((Offset.zero & box.size).contains(local)) return target.widget.url;
    }
    return null;
  }
}

class _MarkdownTapTarget extends StatefulWidget {
  const _MarkdownTapTarget({
    required this.targets,
    required this.url,
    required this.child,
  });

  final _MarkdownTapTargets targets;
  final String url;
  final Widget child;

  @override
  State<_MarkdownTapTarget> createState() => _MarkdownTapTargetState();
}

class _MarkdownTapTargetState extends State<_MarkdownTapTarget> {
  @override
  void initState() {
    super.initState();
    widget.targets._mounted.add(this);
  }

  @override
  void didUpdateWidget(covariant _MarkdownTapTarget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.targets, widget.targets)) {
      oldWidget.targets._mounted.remove(this);
      widget.targets._mounted.add(this);
    }
  }

  @override
  void dispose() {
    widget.targets._mounted.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

const _pointerEchoWindow = Duration(seconds: 1);

/// Where the citation markers of the message being rendered point.
///
/// Badges read it at build time rather than capturing it: gpt_markdown keeps
/// the badge widgets of an unchanged block, so a captured destination would
/// miss a source line that arrived later in the message.
class _CitationScope extends InheritedWidget {
  _CitationScope({required this.content, required super.child});

  final String content;
  late final Map<int, String> sources = markdownCitationSources(content);

  static String? urlOf(BuildContext context, String number) => context
      .dependOnInheritedWidgetOfExactType<_CitationScope>()
      ?.sources[int.tryParse(number)];

  @override
  bool updateShouldNotify(_CitationScope oldWidget) =>
      oldWidget.content != content;
}

/// The numbered badge a citation marker such as `[1]` renders as.
///
/// It keeps the renderer's own badge look. With a destination it is a link:
/// inside a mobile selectable body the raw-pointer [targets] open it, and
/// elsewhere it takes the tap itself.
class _CitationBadge extends StatelessWidget {
  const _CitationBadge({
    required this.number,
    required this.onOpen,
    required this.targets,
    required this.optOutOfSelection,
  });

  final String number;
  final ValueChanged<String> onOpen;
  final _MarkdownTapTargets? targets;
  final bool optOutOfSelection;

  @override
  Widget build(BuildContext context) {
    final badge = SizedBox(
      width: 20,
      height: 20,
      child: Material(
        color: Theme.of(context).colorScheme.onInverseSurface,
        shape: const OvalBorder(),
        child: FittedBox(fit: BoxFit.scaleDown, child: Text(number)),
      ),
    );
    final destination = _CitationScope.urlOf(context, number);
    // An inert badge is named once, by its paragraph's text.
    if (destination == null) return ExcludeSemantics(child: badge);
    final targets = this.targets;
    void open() => onOpen(destination);
    final Widget link = targets != null
        ? _MarkdownTapTarget(targets: targets, url: destination, child: badge)
        : GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onTap: open,
            child: MouseRegion(cursor: SystemMouseCursors.click, child: badge),
          );
    // A lone "1" tells a screen reader nothing: the badge is announced as
    // the source it opens, and offers the tap a finger would make. As its own
    // node, its link flag no longer spreads to the sentence it cites.
    final semantic = Semantics(
      container: true,
      link: true,
      linkUrl: Uri.tryParse(destination),
      label: _citationBadgeLabel(context, number, destination),
      excludeSemantics: true,
      onTap: open,
      child: link,
    );
    return optOutOfSelection
        ? SelectionContainer.disabled(child: semantic)
        : semantic;
  }
}

/// "Source 1, example.com": the badge's number and the site it opens.
String _citationBadgeLabel(BuildContext context, String number, String url) {
  final source = '${AppLocalizations.of(context)!.sourceLabel} $number';
  final host = Uri.tryParse(url)?.host ?? '';
  final site = host.startsWith('www.') ? host.substring(4) : host;
  return site.isEmpty ? source : '$source, $site';
}

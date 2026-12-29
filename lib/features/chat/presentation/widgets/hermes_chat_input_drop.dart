// SPDX-License-Identifier: MIT
part of 'hermes_chat_input.dart';

/// Connects the whole chat pane's desktop target to its current composer.
class HermesChatAttachmentController {
  _HermesChatInputState? _host;

  bool get canDrop {
    final host = _host;
    return host != null &&
        host.mounted &&
        host.widget.mediaPicker is HermesMediaDropPort &&
        host._mayStartMedia &&
        host._ownsUi(host._accountIdentity, host._uiOwner);
  }

  Future<void> drop(List<String> paths) async {
    final host = _host;
    if (host != null && host.mounted) await host._chooseFiles(paths: paths);
  }
}

/// Uses the ordinary chat's desktop mechanism and supplied, unchanged overlay.
class HermesChatDropTarget extends StatefulWidget {
  const HermesChatDropTarget({
    super.key,
    required this.controller,
    required this.overlayBuilder,
    required this.child,
  });

  final HermesChatAttachmentController controller;
  final WidgetBuilder overlayBuilder;
  final Widget child;

  @override
  State<HermesChatDropTarget> createState() => _HermesChatDropTargetState();
}

class _HermesChatDropTargetState extends State<HermesChatDropTarget> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    if (!PlatformUI.isDesktop) return widget.child;
    return DropTarget(
      enable: ModalRoute.of(context)?.isCurrent ?? true,
      onDragEntered: (_) {
        if (widget.controller.canDrop) setState(() => _hover = true);
      },
      onDragExited: (_) => setState(() => _hover = false),
      onDragDone: (details) {
        setState(() => _hover = false);
        unawaited(
          widget.controller.drop([for (final file in details.files) file.path]),
        );
      },
      child: Stack(
        children: [
          widget.child,
          if (_hover && widget.controller.canDrop)
            widget.overlayBuilder(context),
        ],
      ),
    );
  }
}

// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/layout_class.dart';
import '../desktop/desktop_chat_shell.dart';

/// Router-owned workspace chrome shared by home, chat, search, and projects.
///
/// Desktop keeps its shell mounted as destinations change, including those
/// that omit the sidebar. Mobile contributes no extra navigator or wrapper.
class AdaptiveWorkspaceShell extends StatelessWidget {
  const AdaptiveWorkspaceShell({
    super.key,
    required this.location,
    required this.child,
  });

  final Uri location;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!AppLayoutClass.of(context).isSplit) return child;

    return DesktopChatShell(
      location: location,
      selectedConversationId: _conversationIdFrom(location),
      child: child,
    );
  }

  int? _conversationIdFrom(Uri uri) {
    final segments = uri.pathSegments;
    if (segments.length != 2 || segments.first != 'chat') return null;
    return int.tryParse(segments.last);
  }
}

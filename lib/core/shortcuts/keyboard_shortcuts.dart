// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../config/platform_ui.dart';

/// Intent for creating a new conversation
class NewConversationIntent extends Intent {
  const NewConversationIntent();
}

/// Intent for opening settings
class OpenSettingsIntent extends Intent {
  const OpenSettingsIntent();
}

/// Intent for opening the workspace search route.
class OpenSearchIntent extends Intent {
  const OpenSearchIntent();
}

/// Global keyboard shortcuts configuration
class AppShortcuts {
  static Map<ShortcutActivator, Intent> get shortcuts => {
    // Ctrl+N: New conversation
    const SingleActivator(LogicalKeyboardKey.keyN, control: true):
        const NewConversationIntent(),
    // Ctrl+,: Open settings (common desktop pattern)
    const SingleActivator(LogicalKeyboardKey.comma, control: true):
        const OpenSettingsIntent(),
    const SingleActivator(LogicalKeyboardKey.keyK, control: true):
        const OpenSearchIntent(),
    if (PlatformUI.isMacOS) ...{
      const SingleActivator(LogicalKeyboardKey.keyN, meta: true):
          const NewConversationIntent(),
      const SingleActivator(LogicalKeyboardKey.comma, meta: true):
          const OpenSettingsIntent(),
      const SingleActivator(LogicalKeyboardKey.keyK, meta: true):
          const OpenSearchIntent(),
    },
  };
}

/// Action for creating a new conversation
class NewConversationAction extends Action<NewConversationIntent> {
  final VoidCallback onNewConversation;

  NewConversationAction({required this.onNewConversation});

  @override
  Object? invoke(NewConversationIntent intent) {
    onNewConversation();
    return null;
  }
}

/// Action for opening settings
class OpenSettingsAction extends Action<OpenSettingsIntent> {
  final VoidCallback onOpenSettings;

  OpenSettingsAction({required this.onOpenSettings});

  @override
  Object? invoke(OpenSettingsIntent intent) {
    onOpenSettings();
    return null;
  }
}

/// Action for opening search.
class OpenSearchAction extends Action<OpenSearchIntent> {
  OpenSearchAction({required this.onOpenSearch});

  final VoidCallback onOpenSearch;

  @override
  Object? invoke(OpenSearchIntent intent) {
    onOpenSearch();
    return null;
  }
}

/// Widget that provides global keyboard shortcuts
class AppShortcutsWrapper extends StatelessWidget {
  final Widget child;
  final VoidCallback onNewConversation;
  final VoidCallback onOpenSettings;
  final VoidCallback? onOpenSearch;

  const AppShortcutsWrapper({
    super.key,
    required this.child,
    required this.onNewConversation,
    required this.onOpenSettings,
    this.onOpenSearch,
  });

  @override
  Widget build(BuildContext context) {
    return Shortcuts(
      shortcuts: AppShortcuts.shortcuts,
      child: Actions(
        actions: {
          NewConversationIntent: NewConversationAction(
            onNewConversation: onNewConversation,
          ),
          OpenSettingsIntent: OpenSettingsAction(
            onOpenSettings: onOpenSettings,
          ),
          if (onOpenSearch != null)
            OpenSearchIntent: OpenSearchAction(onOpenSearch: onOpenSearch!),
        },
        child: Focus(autofocus: true, child: child),
      ),
    );
  }
}

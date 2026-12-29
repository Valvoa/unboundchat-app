// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show KeyEventDeviceType;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../../core/config/platform_ui.dart';

/// Shared desktop send policy for key events and IM-delivered newline edits.
///
/// The composer keeps ownership of suggestions, admission and send diagnostics.
final class ComposerSendShortcut extends TextInputFormatter {
  /// Uses the same admission check and submission path as the send button.
  ComposerSendShortcut({
    required this.controller,
    required this.focusNode,
    required this.suggestionsOpen,
    required this.canSend,
    required this.send,
  }) {
    focusNode.addListener(_focusChanged);
  }

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool Function() suggestionsOpen;
  final bool Function() canSend;
  final VoidCallback send;
  bool _handledPress = false;
  bool _disposed = false;

  static bool _composing(TextEditingValue value) =>
      value.composing.isValid && !value.composing.isCollapsed;

  static bool _enter(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter;

  bool get _shiftOnly {
    final keyboard = HardwareKeyboard.instance;
    return keyboard.isShiftPressed &&
        !keyboard.isControlPressed &&
        !keyboard.isAltPressed &&
        !keyboard.isMetaPressed;
  }

  void _focusChanged() {
    if (!focusNode.hasFocus) _handledPress = false;
  }

  /// Called after the composer's suggestion handler has had first refusal.
  KeyEventResult handleKeyEvent(FocusNode node, KeyEvent event) {
    if (!HardwareKeyboard.instance.isShiftPressed ||
        (event is KeyUpEvent && _enter(event.logicalKey))) {
      _handledPress = false;
    }
    if (!PlatformUI.isDesktop ||
        event.deviceType != KeyEventDeviceType.keyboard ||
        suggestionsOpen() ||
        _composing(controller.value) ||
        !_shiftOnly ||
        !_enter(event.logicalKey)) {
      return KeyEventResult.ignored;
    }
    // Consume repeats even after settlement, protecting a subsequent draft.
    if (event is KeyDownEvent && !_handledPress) {
      _handledPress = true;
      if (canSend()) send();
    }
    return KeyEventResult.handled;
  }

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (!PlatformUI.isDesktop ||
        !focusNode.hasFocus ||
        !_shiftOnly ||
        suggestionsOpen() ||
        _composing(oldValue) ||
        _composing(newValue) ||
        !oldValue.selection.isValid ||
        oldValue.selection.end > oldValue.text.length) {
      return newValue;
    }
    // Match a single newline replacing the selection, not a multiline paste or
    // commit that also changes text. Preserve the entire pre-shortcut draft.
    final newline = oldValue.replaced(oldValue.selection, '\n');
    if (newValue.text != newline.text ||
        newValue.selection != newline.selection) {
      return newValue;
    }
    if (!_handledPress) {
      _handledPress = true;
      if (canSend()) {
        // EditableText applies the formatter's result after this returns.
        // Submit after that batch, otherwise its write can restore a sent draft.
        scheduleMicrotask(() {
          if (!_disposed &&
              focusNode.hasFocus &&
              controller.value == oldValue &&
              !suggestionsOpen() &&
              canSend()) {
            send();
          }
        });
      }
    }
    // If the IM hides Enter up/repeat too, Shift release rearms the shortcut.
    return oldValue;
  }

  /// Cancels pending IM submissions before the controller is disposed.
  void dispose() {
    _disposed = true;
    focusNode.removeListener(_focusChanged);
  }
}

/// Keeps the two composer tooltips aligned without adding localized copy.
String composerSendTooltip(String sendMessage) =>
    PlatformUI.isDesktop ? '$sendMessage (Shift+Enter)' : sendMessage;

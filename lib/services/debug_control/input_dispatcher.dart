// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';

import '../../core/async/bounded.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Synthesizes user input events for the agent harness.
///
/// Distinct from `WidgetTester` because that runs only inside `flutter_test`
/// — here we drive the live app the same way real users would (pointer
/// events through `GestureBinding`, text edits through the focused
/// `EditableText`, navigation through the root `NavigatorState`).
class InputDispatcher {
  InputDispatcher({required this.navigatorKey});

  final GlobalKey<NavigatorState> navigatorKey;

  static int _nextPointer = 1000;

  /// Tap a widget located via the given strategy.
  ///
  /// `by` is one of `'key'`, `'text'`, `'semanticLabel'`, `'coords'`. For
  /// `'coords'`, `value` is `'x,y'` in logical pixels. Prefer
  /// `'semanticLabel'` over `'coords'` for any widget with an a11y label
  /// — most interactive widgets in this app already populate one.
  Future<void> tap({required String by, required String value}) async {
    Offset? globalCenter;
    switch (by) {
      case 'key':
        globalCenter = _centerOfElement(_findByKey(value));
        break;
      case 'text':
        globalCenter = _centerOfElement(_findByText(value));
        break;
      case 'semanticLabel':
        globalCenter = _centerOfElement(_findBySemanticLabel(value));
        break;
      case 'coords':
        final parts = value.split(',');
        if (parts.length != 2) throw 'coords format: "x,y"';
        globalCenter = Offset(
          double.parse(parts[0].trim()),
          double.parse(parts[1].trim()),
        );
        break;
      default:
        throw 'unknown tap strategy: $by';
    }
    if (globalCenter == null) throw 'tap target not found ($by=$value)';
    await _dispatchTap(globalCenter);
  }

  /// Rapidly tap a target [count] times with [delayMs] between presses.
  ///
  /// Used by the interruption-stress scenario to exercise rapid send taps,
  /// double/triple-clicks on toggles, etc. Resolves the target once and
  /// reuses the coordinate so a re-render between taps doesn't shift the
  /// hit point — that's deliberate, since the goal is to stress what the
  /// app does when the user mashes the same widget, not to chase its
  /// position around the screen.
  Future<void> rapidTap({
    required String by,
    required String value,
    int count = 3,
    int delayMs = 50,
  }) async {
    if (count < 1) throw 'rapidTap.count must be >= 1';
    final clampedDelay = delayMs.clamp(0, 1000);
    Offset? globalCenter;
    switch (by) {
      case 'key':
        globalCenter = _centerOfElement(_findByKey(value));
        break;
      case 'text':
        globalCenter = _centerOfElement(_findByText(value));
        break;
      case 'semanticLabel':
        globalCenter = _centerOfElement(_findBySemanticLabel(value));
        break;
      case 'coords':
        final parts = value.split(',');
        if (parts.length != 2) throw 'coords format: "x,y"';
        globalCenter = Offset(
          double.parse(parts[0].trim()),
          double.parse(parts[1].trim()),
        );
        break;
      default:
        throw 'unknown rapidTap strategy: $by';
    }
    if (globalCenter == null) {
      throw 'rapidTap target not found ($by=$value)';
    }
    for (var i = 0; i < count; i++) {
      await _dispatchTap(globalCenter);
      if (i < count - 1 && clampedDelay > 0) {
        await Future<void>.delayed(Duration(milliseconds: clampedDelay));
      }
    }
  }

  /// Insert text into the currently-focused [EditableText]. If [submit] is
  /// true, fire the field's `onSubmitted` afterwards.
  Future<void> type({required String text, bool submit = false}) async {
    final editable = _focusedEditable();
    if (editable == null) throw 'no focused EditableText';
    final controller = editable.widget.controller;
    final old = controller.value;
    final selection = old.selection.isValid
        ? old.selection
        : TextSelection.collapsed(offset: old.text.length);
    final start = selection.start;
    final end = selection.end;
    final newText = old.text.replaceRange(start, end, text);
    editable.updateEditingValue(
      TextEditingValue(
        text: newText,
        selection: TextSelection.collapsed(offset: start + text.length),
      ),
    );
    if (submit) {
      editable.performAction(
        editable.widget.textInputAction ?? TextInputAction.done,
      );
    }
  }

  /// Synthesize a hardware key. Supports a small symbolic vocabulary:
  /// `enter`, `escape`, `tab`, `backspace`, `delete`. Falls back to
  /// matching against [LogicalKeyboardKey.knownLogicalKeys] by debug name.
  Future<void> key(String name) async {
    final lk = _resolveLogicalKey(name);
    if (lk == null) throw 'unknown key: $name';
    final pk = _resolvePhysicalKey(lk);

    final down = KeyDownEvent(
      logicalKey: lk,
      physicalKey: pk,
      timeStamp: Duration.zero,
    );
    final up = KeyUpEvent(
      logicalKey: lk,
      physicalKey: pk,
      timeStamp: Duration.zero,
    );
    HardwareKeyboard.instance.handleKeyEvent(down);
    HardwareKeyboard.instance.handleKeyEvent(up);
  }

  /// Scroll the [Scrollable] under the given coordinate by `delta` pixels.
  Future<void> scroll({required Offset at, required Offset delta}) async {
    final ev = PointerScrollEvent(
      timeStamp: Duration.zero,
      position: at,
      scrollDelta: delta,
    );
    GestureBinding.instance.handlePointerEvent(ev);
  }

  /// Push a route location (e.g. `/settings`, `/chat/42`) on the app
  /// router. `name` was a named-route string before P112; locations are a
  /// superset (the old `/` and `/settings` names remain valid locations).
  Future<Object?> route(String name, {Object? arguments}) async {
    final ctx = navigatorKey.currentContext;
    if (ctx == null) throw 'navigator not mounted';
    final router = GoRouter.of(ctx);
    final activated = Completer<void>();
    void changed() {
      if (!activated.isCompleted) activated.complete();
    }

    router.routerDelegate.addListener(changed);
    try {
      // The push result belongs to the later pop; only activation belongs
      // to this input command. Forward early navigation errors to its waiter.
      unawaited(
        router
            .push<Object?>(name, extra: arguments)
            .then<void>(
              (_) {},
              onError: (Object error, StackTrace stack) {
                AppLogger.instance.event(
                  LogEvents.toolsHarnessDegraded,
                  fields: {'operation': LogValue.token('route_navigation')},
                  error: error,
                );
                if (!activated.isCompleted) {
                  activated.completeError(error, stack);
                }
              },
            ),
      );
      await bounded(
        activated.future,
        within: const Duration(seconds: 10),
        onTimeout: LogEvents.toolsHarnessDegraded,
      );
      await WidgetsBinding.instance.endOfFrame;
      return null;
    } finally {
      router.routerDelegate.removeListener(changed);
    }
  }

  // ───── Element lookup ─────

  Element? _findByKey(String value) {
    final root = WidgetsBinding.instance.rootElement;
    if (root == null) return null;
    Element? hit;
    void visit(Element e) {
      if (hit != null) return;
      final k = e.widget.key;
      if (k is ValueKey && k.value == value) {
        hit = e;
        return;
      }
      if (k is Key && k.toString().contains(value)) {
        hit = e;
        return;
      }
      e.visitChildElements(visit);
    }

    root.visitChildElements(visit);
    return hit;
  }

  Element? _findByText(String value) {
    final root = WidgetsBinding.instance.rootElement;
    if (root == null) return null;
    Element? hit;
    void visit(Element e) {
      if (hit != null) return;
      final w = e.widget;
      if (w is Text && w.data == value) {
        hit = e;
        return;
      }
      e.visitChildElements(visit);
    }

    root.visitChildElements(visit);
    return hit;
  }

  /// Find the first [Semantics] widget whose `properties.label` equals
  /// [value]. Mirrors the label extraction the widget inspector exposes
  /// in `app.observe` snapshots, so an agent can tap whatever it sees.
  Element? _findBySemanticLabel(String value) {
    final root = WidgetsBinding.instance.rootElement;
    if (root == null) return null;
    Element? hit;
    void visit(Element e) {
      if (hit != null) return;
      final w = e.widget;
      if (w is Semantics && w.properties.label == value) {
        hit = e;
        return;
      }
      e.visitChildElements(visit);
    }

    root.visitChildElements(visit);
    return hit;
  }

  Offset? _centerOfElement(Element? e) {
    if (e == null) return null;
    final ro = e.renderObject;
    if (ro is! RenderBox || !ro.hasSize) return null;
    return ro.localToGlobal(ro.size.center(Offset.zero));
  }

  EditableTextState? _focusedEditable() {
    final focus = FocusManager.instance.primaryFocus;
    if (focus == null) return null;
    final ctx = focus.context;
    if (ctx == null) return null;
    EditableTextState? found;
    void visit(Element e) {
      if (found != null) return;
      if (e is StatefulElement && e.state is EditableTextState) {
        found = e.state as EditableTextState;
        return;
      }
      e.visitChildElements(visit);
    }

    (ctx as Element).visitChildElements(visit);
    if (found == null) {
      // Walk up to find the EditableText in the focused subtree.
      ctx.visitAncestorElements((a) {
        if (a is StatefulElement && a.state is EditableTextState) {
          found = a.state as EditableTextState;
          return false;
        }
        return true;
      });
    }
    return found;
  }

  // ───── Pointer dispatch ─────

  Future<void> _dispatchTap(Offset global) async {
    final pointer = _nextPointer++;
    final down = PointerDownEvent(
      pointer: pointer,
      position: global,
      timeStamp: Duration.zero,
    );
    final up = PointerUpEvent(
      pointer: pointer,
      position: global,
      timeStamp: const Duration(milliseconds: 30),
    );
    GestureBinding.instance.handlePointerEvent(down);
    // Tiny gap helps hold-to-detect gestures register as taps, not drags.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    GestureBinding.instance.handlePointerEvent(up);
  }

  // ───── Key resolution ─────

  LogicalKeyboardKey? _resolveLogicalKey(String name) {
    switch (name.toLowerCase()) {
      case 'enter':
      case 'return':
        return LogicalKeyboardKey.enter;
      case 'esc':
      case 'escape':
        return LogicalKeyboardKey.escape;
      case 'tab':
        return LogicalKeyboardKey.tab;
      case 'backspace':
        return LogicalKeyboardKey.backspace;
      case 'delete':
        return LogicalKeyboardKey.delete;
      case 'space':
        return LogicalKeyboardKey.space;
      case 'arrowup':
      case 'up':
        return LogicalKeyboardKey.arrowUp;
      case 'arrowdown':
      case 'down':
        return LogicalKeyboardKey.arrowDown;
      case 'arrowleft':
      case 'left':
        return LogicalKeyboardKey.arrowLeft;
      case 'arrowright':
      case 'right':
        return LogicalKeyboardKey.arrowRight;
    }
    return null;
  }

  PhysicalKeyboardKey _resolvePhysicalKey(LogicalKeyboardKey lk) {
    if (lk == LogicalKeyboardKey.enter) return PhysicalKeyboardKey.enter;
    if (lk == LogicalKeyboardKey.escape) return PhysicalKeyboardKey.escape;
    if (lk == LogicalKeyboardKey.tab) return PhysicalKeyboardKey.tab;
    if (lk == LogicalKeyboardKey.backspace) {
      return PhysicalKeyboardKey.backspace;
    }
    if (lk == LogicalKeyboardKey.delete) return PhysicalKeyboardKey.delete;
    if (lk == LogicalKeyboardKey.space) return PhysicalKeyboardKey.space;
    if (lk == LogicalKeyboardKey.arrowUp) return PhysicalKeyboardKey.arrowUp;
    if (lk == LogicalKeyboardKey.arrowDown) {
      return PhysicalKeyboardKey.arrowDown;
    }
    if (lk == LogicalKeyboardKey.arrowLeft) {
      return PhysicalKeyboardKey.arrowLeft;
    }
    if (lk == LogicalKeyboardKey.arrowRight) {
      return PhysicalKeyboardKey.arrowRight;
    }
    return PhysicalKeyboardKey.enter;
  }
}

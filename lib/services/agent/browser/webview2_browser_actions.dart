import 'dart:async';

import 'agent_browser_session_service.dart';
import 'browser_cdp_observations.dart';

/// WebView2 input bound to an isolated-world target ticket.
/// Adapted ideas: browser-use, Copyright (c) 2024 Gregor Zunic.
/// Full MIT notice: assets/agent_skills/NOTICE.md.
class WebView2BrowserActions {
  const WebView2BrowserActions({
    required this.transport,
    required this.call,
    required this.targetObject,
    required this.isCurrent,
  });

  final BrowserCdpTransport transport;
  final Future<Map<String, Object?>> Function(
    String method,
    Map<String, Object?> arguments,
  )
  call;
  final Future<String?> Function(Map<String, Object?> owner) targetObject;
  final bool Function() isCurrent;

  static const _keys = <String, int>{
    'Enter': 13,
    'Tab': 9,
    'Escape': 27,
    'Backspace': 8,
    'Delete': 46,
    'ArrowLeft': 37,
    'ArrowUp': 38,
    'ArrowRight': 39,
    'ArrowDown': 40,
    'Home': 36,
    'End': 35,
    'PageUp': 33,
    'PageDown': 34,
    'Space': 32,
  };

  static ({String name, String key, int code, int modifiers})? _keySpec(
    Object? value,
  ) {
    if (value is! String) return null;
    final parts = value.split('+');
    if (parts.length > 2) return null;
    final name = parts.last, modifier = parts.length == 2 ? parts.first : null;
    if (modifier != null &&
        !(modifier == 'Shift' &&
                [
                  'Tab',
                  'ArrowLeft',
                  'ArrowRight',
                  'Home',
                  'End',
                ].contains(name) ||
            ['Control', 'Meta'].contains(modifier) && name == 'A')) {
      return null;
    }
    if (!_keys.containsKey(name) && !(modifier != null && name == 'A')) {
      return null;
    }
    return (
      name: name,
      key: name == 'Space'
          ? ' '
          : name == 'A'
          ? 'a'
          : name,
      code: name == 'A' ? 65 : _keys[name]!,
      modifiers: modifier == 'Control'
          ? 2
          : modifier == 'Meta'
          ? 4
          : modifier == 'Shift'
          ? 8
          : 0,
    );
  }

  static Map<String, Object?> _characterKey(String char) {
    final upper = char.toUpperCase();
    final letter = RegExp(r'^[A-Z]$').hasMatch(upper);
    final digit = RegExp(r'^[0-9]$').hasMatch(char);
    const punctuation = <String, (String, int)>{
      ' ': ('Space', 32),
      ';': ('Semicolon', 186),
      '=': ('Equal', 187),
      ',': ('Comma', 188),
      '-': ('Minus', 189),
      '.': ('Period', 190),
      '/': ('Slash', 191),
      '`': ('Backquote', 192),
      '[': ('BracketLeft', 219),
      r'\': ('Backslash', 220),
      ']': ('BracketRight', 221),
      "'": ('Quote', 222),
    };
    final pair = letter
        ? ('Key$upper', upper.codeUnitAt(0))
        : digit
        ? ('Digit$char', char.codeUnitAt(0))
        : punctuation[char] ?? ('', 0);
    return {
      'key': char,
      'code': pair.$1,
      'windowsVirtualKeyCode': pair.$2,
      'nativeVirtualKeyCode': pair.$2,
    };
  }

  Future<Map<String, Object?>> act(Map<String, Object?> input) async {
    try {
      return await _act(input);
      // log-hygiene: ignore The action result reports uncertainty to the caller; input is never retried.
    } on TimeoutException {
      return _refused('TIMEOUT');
    }
  }

  static Map<String, Object?> _refused(String code) => {
    'ok': false,
    'code': code,
    'input': 'native',
    'beforeRev': 0,
    'afterRev': 0,
    'url': 'http://invalid.invalid/',
    'navigated': false,
    'changedRefs': <String>[],
  };

  Future<Map<String, Object?>> _act(Map<String, Object?> input) async {
    if (['scroll', 'scrollIntoView'].contains(input['action'])) {
      return call('act', input);
    }
    var dispatched = false;
    final prepared = await call('prepareInput', input);
    if (prepared['code'] != 'OK') return prepared;
    if (input['action'] == 'type') {
      final text = input['text'];
      if (text is! String ||
          text.length > 1000 ||
          text.contains(RegExp(r'[\r\t]')) ||
          prepared['multiline'] != true && text.contains('\n')) {
        return _refused('INVALID');
      }
    }
    if (prepared['route'] == 'js') return call('act', input);
    final owner = <String, Object?>{
      'doc': input['doc'],
      'ticket': prepared['ticket'],
    };
    Future<void> check(bool focused) async {
      if (!isCurrent()) throw const _InputRefused('STALE_REF');
      final result = await call('recheckInput', {...owner, 'focused': focused});
      // Stop may win while the page's target reply is still pending.
      if (!isCurrent()) throw const _InputRefused('STALE_REF');
      if (result['code'] != 'OK') {
        throw _InputRefused(result['code'] as String? ?? 'STALE_REF');
      }
    }

    Future<void> send(
      String method,
      Map<String, Object?> args, {
      bool focused = false,
    }) async {
      await check(focused);
      dispatched = true;
      await transport(method, args);
      if (!isCurrent()) throw const _InputRefused('STALE_REF');
    }

    Future<Map<String, Object?>> finish() async {
      final result = await call('finishInput', owner);
      if (dispatched &&
          const [
            'STALE_REF',
            'FRAME_UNAVAILABLE',
            'COVERED',
            'DISABLED',
            'NOT_VISIBLE',
            'NEEDS_USER',
            'NEEDS_NATIVE',
          ].contains(result['code'])) {
        return _refused('TIMEOUT');
      }
      return isCurrent()
          ? result
          : _refused(dispatched ? 'TIMEOUT' : 'STALE_REF');
    }

    try {
      if (prepared['noOp'] == true) return await finish();
      final action = input['action'];
      if (['click', 'check', 'hover'].contains(action)) {
        final point = Map<String, Object?>.from(prepared['point'] as Map);
        await send('Input.dispatchMouseEvent', {
          'type': 'mouseMoved',
          ...point,
        });
        if (action != 'hover') {
          for (final type in ['mousePressed', 'mouseReleased']) {
            await send('Input.dispatchMouseEvent', {
              'type': type,
              ...point,
              'button': 'left',
              'clickCount': 1,
            });
          }
        }
      } else if (['fill', 'type', 'press'].contains(action)) {
        final spec = action == 'press' ? _keySpec(input['key']) : null;
        if (action == 'press' && spec == null) {
          return _refused('INVALID');
        }
        await check(false);
        final objectId = await targetObject(owner);
        if (objectId == null) return _refused('STALE_REF');
        await send('DOM.focus', {'objectId': objectId});
        if (action == 'press') {
          final key = spec!.name;
          final args = <String, Object?>{
            'key': spec.key,
            'windowsVirtualKeyCode': spec.code,
            'nativeVirtualKeyCode': spec.code,
            if (spec.modifiers != 0) 'modifiers': spec.modifiers,
            if (key == 'A') 'code': 'KeyA',
          };
          await send('Input.dispatchKeyEvent', {
            'type': 'keyDown',
            ...args,
            if (key == 'Enter' || key == 'Space') ...{
              'text': key == 'Enter' ? '\r' : ' ',
              'unmodifiedText': key == 'Enter' ? '\r' : ' ',
            },
          }, focused: true);
          await send('Input.dispatchKeyEvent', {
            'type': 'keyUp',
            ...args,
          }, focused: key != 'Tab');
        } else {
          final caret = await call('inputCaret', owner);
          if (caret['code'] != 'OK') throw const _InputRefused('STALE_REF');
          Future<void> pressCaretKey(Object? key) async {
            final spec = _keySpec(key);
            if (spec == null) throw const _InputRefused('INVALID');
            final args = <String, Object?>{
              'key': spec.key,
              'windowsVirtualKeyCode': spec.code,
              'nativeVirtualKeyCode': spec.code,
              if (spec.modifiers != 0) 'modifiers': spec.modifiers,
              if (spec.name == 'A') 'code': 'KeyA',
            };
            for (final type in ['keyDown', 'keyUp']) {
              await send('Input.dispatchKeyEvent', {
                'type': type,
                ...args,
              }, focused: true);
            }
          }

          // Email fields require native selection rather than DOM ranges.
          if (caret['key'] != null) await pressCaretKey(caret['key']);
          if (input['text'] == '' &&
              (action == 'fill' || input['clear'] == true)) {
            await pressCaretKey('Backspace');
          }
          if (action == 'type') {
            // Keep bulk text bounded, then wake keyup-driven widgets. Every
            // tail event checks focus and sensitivity before it is sent.
            final chars = (input['text'] as String).runes
                .map(String.fromCharCode)
                .toList();
            final split = (chars.length - 3).clamp(0, chars.length);
            if (split > 0) {
              await send('Input.insertText', {
                'text': chars.take(split).join(),
              }, focused: true);
            }
            for (final char in chars.skip(split)) {
              if (char == '\n') {
                await send('Input.insertText', {'text': char}, focused: true);
              } else {
                final args = _characterKey(char);
                await send('Input.dispatchKeyEvent', {
                  'type': 'keyDown',
                  ...args,
                }, focused: true);
                await send('Input.dispatchKeyEvent', {
                  'type': 'char',
                  ...args,
                  'text': char,
                  'unmodifiedText': char,
                }, focused: true);
                await send('Input.dispatchKeyEvent', {
                  'type': 'keyUp',
                  ...args,
                }, focused: true);
              }
            }
          } else {
            await send('Input.insertText', {
              'text': input['text'],
            }, focused: true);
          }
        }
      } else {
        return call('act', input);
      }
      return await finish();
    } on TimeoutException {
      rethrow;
    } on BrowserSessionException {
      rethrow;
      // log-hygiene: ignore The action result reports uncertainty to the caller; input is never retried.
    } on Object catch (error) {
      return _refused(
        dispatched
            ? 'TIMEOUT'
            : error is _InputRefused
            ? error.code
            : 'STALE_REF',
      );
    }
  }
}

class _InputRefused implements Exception {
  const _InputRefused(this.code);
  final String code;
}

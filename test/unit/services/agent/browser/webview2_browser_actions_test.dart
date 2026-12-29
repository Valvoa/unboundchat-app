// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/webview2_browser_actions.dart';

void main() {
  late List<(String, Map<String, Object?>)> messages;
  late List<String> calls;
  var current = true;
  var route = 'native';
  var multiline = false;
  String? finishCode;
  String? failMethod;
  String? retireMethod;
  String? caretKey;
  Future<Map<String, Object?>> call(
    String method,
    Map<String, Object?> args,
  ) async {
    calls.add(method);
    if (method == retireMethod) current = false;
    return switch (method) {
      'prepareInput' => {
        'code': 'OK',
        'ticket': 1,
        'point': {'x': 22, 'y': 44},
        'route': route,
        'multiline': multiline,
      },
      'act' => {'code': 'OK', 'input': 'js'},
      'finishInput' => {'code': finishCode ?? 'OK', 'input': 'native'},
      'inputCaret' => {'code': 'OK', 'key': ?caretKey},
      _ => {'code': 'OK'},
    };
  }

  WebView2BrowserActions actions() => WebView2BrowserActions(
    transport: (method, args) async {
      messages.add((method, args));
      if (method == failMethod && args['type'] == 'mousePressed') {
        throw TimeoutException('test timeout');
      }
      return <String, Object?>{};
    },
    call: call,
    targetObject: (_) async => 'pinned-object',
    isCurrent: () => current,
  );
  List<Map<String, Object?>> wire() =>
      messages.map((item) => {'method': item.$1, 'args': item.$2}).toList();
  setUp(() {
    messages = [];
    calls = [];
    current = true;
    route = 'native';
    multiline = false;
    failMethod = null;
    finishCode = null;
    retireMethod = null;
    caretKey = null;
  });
  for (final phase in ['prepareInput', 'recheckInput', 'finishInput']) {
    test(
      '$phase timeout is unknown, never stale or an escaped error',
      () async {
        final guarded = WebView2BrowserActions(
          call: (method, args) async {
            if (method == phase) throw TimeoutException('test deadline');
            return call(method, args);
          },
          transport: (method, args) async {
            messages.add((method, args));
            return <String, Object?>{};
          },
          targetObject: (_) async => 'pinned-object',
          isCurrent: () => true,
        );
        final result = await guarded.act({'action': 'click'});
        expect(result['code'], 'TIMEOUT');
        expect(result['ok'], false);
        expect(messages, hasLength(phase == 'finishInput' ? 3 : 0));
      },
    );
  }
  test('typed page rejection is preserved by native input checks', () async {
    const error = BrowserSessionException(
      status: BrowserNavigationStatus.failed,
      errorType: 'browser_native_action_unknown',
    );
    final guarded = WebView2BrowserActions(
      call: (method, args) async {
        if (method == 'recheckInput') throw error;
        return call(method, args);
      },
      transport: (method, args) async => <String, Object?>{},
      targetObject: (_) async => 'pinned-object',
      isCurrent: () => true,
    );
    await expectLater(guarded.act({'action': 'click'}), throwsA(same(error)));
  });
  test('click uses a checked point for move, down and up', () async {
    final result = await actions().act({
      'doc': 'page',
      'ref': 'opaque',
      'action': 'click',
    });
    expect(result['input'], 'native');
    expect(wire(), [
      {
        'method': 'Input.dispatchMouseEvent',
        'args': {'type': 'mouseMoved', 'x': 22, 'y': 44},
      },
      {
        'method': 'Input.dispatchMouseEvent',
        'args': {
          'type': 'mousePressed',
          'x': 22,
          'y': 44,
          'button': 'left',
          'clickCount': 1,
        },
      },
      {
        'method': 'Input.dispatchMouseEvent',
        'args': {
          'type': 'mouseReleased',
          'x': 22,
          'y': 44,
          'button': 'left',
          'clickCount': 1,
        },
      },
    ]);
    expect(calls.where((item) => item == 'recheckInput'), hasLength(3));
  });
  test('text focuses the pinned object and uses one native insert', () async {
    await actions().act({
      'doc': 'page',
      'ref': 'opaque',
      'action': 'fill',
      'text': 'twenty chars of text',
    });
    expect(wire(), [
      {
        'method': 'DOM.focus',
        'args': {'objectId': 'pinned-object'},
      },
      {
        'method': 'Input.insertText',
        'args': {'text': 'twenty chars of text'},
      },
    ]);
    expect(calls, contains('inputCaret'));
  });
  test('type inserts bulk once then sends checked key triplets', () async {
    final result = await actions().act({
      'doc': 'page',
      'ref': 'opaque',
      'action': 'type',
      'text': 'helloaz9',
    });
    expect(result['code'], 'OK');
    expect(messages[1].$1, 'Input.insertText');
    expect(messages[1].$2, {'text': 'hello'});
    final tail = messages.skip(2).map((message) => message.$2).toList();
    expect(tail, hasLength(9));
    for (var index = 0; index < 3; index++) {
      final char = ['a', 'z', '9'][index];
      final code = ['KeyA', 'KeyZ', 'Digit9'][index];
      final vk = [65, 90, 57][index];
      expect(tail[index * 3], {
        'type': 'keyDown',
        'key': char,
        'code': code,
        'windowsVirtualKeyCode': vk,
        'nativeVirtualKeyCode': vk,
      });
      expect(tail[index * 3 + 1], {
        'type': 'char',
        'key': char,
        'code': code,
        'windowsVirtualKeyCode': vk,
        'nativeVirtualKeyCode': vk,
        'text': char,
        'unmodifiedText': char,
      });
      expect(tail[index * 3 + 2], {
        'type': 'keyUp',
        'key': char,
        'code': code,
        'windowsVirtualKeyCode': vk,
        'nativeVirtualKeyCode': vk,
      });
    }
    expect(calls.where((method) => method == 'recheckInput'), hasLength(12));
  });
  for (final replacing in [true, false]) {
    test(
      'email caret uses native keys before ${replacing ? 'replace' : 'append'}',
      () async {
        caretKey = replacing ? 'Control+A' : 'End';
        final result = await actions().act({
          'doc': 'page',
          'ref': 'opaque',
          'action': replacing ? 'fill' : 'type',
          'text': 'x',
        });
        expect(result['code'], 'OK');
        final args = {
          'key': replacing ? 'a' : 'End',
          'windowsVirtualKeyCode': replacing ? 65 : 35,
          'nativeVirtualKeyCode': replacing ? 65 : 35,
          if (replacing) 'modifiers': 2,
          if (replacing) 'code': 'KeyA',
        };
        expect(wire().take(3).toList(), [
          {
            'method': 'DOM.focus',
            'args': {'objectId': 'pinned-object'},
          },
          {
            'method': 'Input.dispatchKeyEvent',
            'args': {'type': 'keyDown', ...args},
          },
          {
            'method': 'Input.dispatchKeyEvent',
            'args': {'type': 'keyUp', ...args},
          },
        ]);
        expect(
          calls.where((method) => method == 'recheckInput'),
          hasLength(messages.length + 1),
        );
        expect(calls, isNot(contains('act')));
      },
    );
  }
  test('empty email replacement deletes the native selection', () async {
    caretKey = 'Control+A';
    final result = await actions().act({
      'doc': 'page',
      'ref': 'opaque',
      'action': 'fill',
      'text': '',
    });
    expect(result['code'], 'OK');
    expect(wire().skip(3).take(2).toList(), [
      {
        'method': 'Input.dispatchKeyEvent',
        'args': {
          'type': 'keyDown',
          'key': 'Backspace',
          'windowsVirtualKeyCode': 8,
          'nativeVirtualKeyCode': 8,
        },
      },
      {
        'method': 'Input.dispatchKeyEvent',
        'args': {
          'type': 'keyUp',
          'key': 'Backspace',
          'windowsVirtualKeyCode': 8,
          'nativeVirtualKeyCode': 8,
        },
      },
    ]);
    expect(
      calls.where((method) => method == 'recheckInput'),
      hasLength(messages.length + 1),
    );
  });
  test('focus change during email selection prevents text dispatch', () async {
    caretKey = 'Control+A';
    var changed = false;
    final guarded = WebView2BrowserActions(
      call: (method, args) async => method == 'recheckInput' && changed
          ? {'code': 'NEEDS_USER'}
          : call(method, args),
      transport: (method, args) async {
        messages.add((method, args));
        if (args['type'] == 'keyDown') changed = true;
        return <String, Object?>{};
      },
      targetObject: (_) async => 'pinned-object',
      isCurrent: () => true,
    );
    final result = await guarded.act({
      'doc': 'page',
      'ref': 'opaque',
      'action': 'fill',
      'text': 'never',
    });
    expect(result['code'], 'TIMEOUT');
    expect(messages, hasLength(2));
    expect(
      messages.where((message) => message.$1 == 'Input.insertText'),
      isEmpty,
    );
    expect(calls, isNot(contains('finishInput')));
  });
  for (final text in ['x\ry', 'x\ty', 'x\ny', 'x' * 1001]) {
    test(
      'invalid type text refuses before native input: ${text.length}',
      () async {
        final result = await actions().act({
          'doc': 'page',
          'ref': 'opaque',
          'action': 'type',
          'text': text,
        });
        expect(result['code'], 'INVALID');
        expect(messages, isEmpty);
      },
    );
  }
  test('multiline type uses insertText for every newline', () async {
    multiline = true;
    final result = await actions().act({
      'doc': 'page',
      'ref': 'opaque',
      'action': 'type',
      'text': 'line one\n\n',
    });
    expect(result['code'], 'OK');
    expect(messages.where((message) => message.$2['key'] == '\n'), isEmpty);
    expect(
      messages.where((message) => message.$2['text'] == '\n'),
      hasLength(2),
    );
    expect(
      messages
          .where((message) => message.$2['text'] == '\n')
          .every((message) => message.$1 == 'Input.insertText'),
      isTrue,
    );
  });
  for (final phase in ['bulk', 'keyDown', 'keyUp']) {
    test('focus change after $phase stops every later native event', () async {
      var secretFocused = false;
      final guarded = WebView2BrowserActions(
        call: (method, args) async => method == 'recheckInput' && secretFocused
            ? {'code': 'NEEDS_USER'}
            : call(method, args),
        transport: (method, args) async {
          messages.add((method, args));
          if (phase == 'bulk' && method == 'Input.insertText' ||
              args['type'] == phase) {
            secretFocused = true;
          }
          return <String, Object?>{};
        },
        targetObject: (_) async => 'pinned-object',
        isCurrent: () => true,
      );
      final result = await guarded.act({
        'doc': 'page',
        'ref': 'opaque',
        'action': 'type',
        'text': 'helloaz9',
      });
      expect(result['code'], 'TIMEOUT');
      expect(
        messages,
        hasLength(
          phase == 'bulk'
              ? 2
              : phase == 'keyDown'
              ? 3
              : 5,
        ),
      );
      expect(calls, isNot(contains('act')));
    });
  }
  test(
    'Enter sends native key down and up with browser default text',
    () async {
      await actions().act({
        'doc': 'page',
        'ref': 'opaque',
        'action': 'press',
        'key': 'Enter',
      });
      expect(messages.map((item) => item.$1), [
        'DOM.focus',
        'Input.dispatchKeyEvent',
        'Input.dispatchKeyEvent',
      ]);
      expect(messages[1].$2, {
        'type': 'keyDown',
        'key': 'Enter',
        'windowsVirtualKeyCode': 13,
        'nativeVirtualKeyCode': 13,
        'text': '\r',
        'unmodifiedText': '\r',
      });
      expect(messages[2].$2['type'], 'keyUp');
    },
  );
  test(
    'selection chord carries modifiers and blocks modified submit',
    () async {
      expect(
        (await actions().act({
          'doc': 'page',
          'ref': 'opaque',
          'action': 'press',
          'key': 'Control+A',
        }))['code'],
        'OK',
      );
      expect(messages[1].$2, {
        'type': 'keyDown',
        'key': 'a',
        'code': 'KeyA',
        'modifiers': 2,
        'windowsVirtualKeyCode': 65,
        'nativeVirtualKeyCode': 65,
      });
      messages.clear();
      expect(
        (await actions().act({
          'doc': 'page',
          'ref': 'opaque',
          'action': 'press',
          'key': 'Control+Enter',
        }))['code'],
        'INVALID',
      );
      expect(messages, isEmpty);
    },
  );
  test(
    'timeout after mouse down stays unknown with no up, retry or JS',
    () async {
      failMethod = 'Input.dispatchMouseEvent';
      final result = await actions().act({
        'doc': 'page',
        'ref': 'opaque',
        'action': 'click',
      });
      expect(result['code'], 'TIMEOUT');
      expect(messages, hasLength(2));
      expect(messages.last.$2['type'], 'mousePressed');
      expect(calls, isNot(contains('act')));
      expect(calls, isNot(contains('finishInput')));
    },
  );
  test(
    'a replaced target after dispatch is unknown, never retryable',
    () async {
      finishCode = 'STALE_REF';
      final result = await actions().act({
        'doc': 'page',
        'ref': 'opaque',
        'action': 'check',
      });
      expect(result['code'], 'TIMEOUT');
      expect(messages, hasLength(3));
      expect(calls.where((call) => call == 'act'), isEmpty);
    },
  );
  test('retired owner has no input and no late success', () async {
    current = false;
    final result = await actions().act({
      'doc': 'page',
      'ref': 'opaque',
      'action': 'fill',
      'text': 'never',
    });
    expect(result['code'], 'STALE_REF');
    expect(messages, isEmpty);
  });
  test('date route is chosen before input, with no native attempt', () async {
    route = 'js';
    final result = await actions().act({
      'doc': 'page',
      'ref': 'opaque',
      'action': 'fill',
      'text': '2026-10-08',
    });
    expect(result['input'], 'js');
    expect(messages, isEmpty);
    expect(calls, ['prepareInput', 'act']);
  });
  for (final phase in ['recheckInput', 'finishInput']) {
    test('Stop during $phase keeps the native result safe', () async {
      current = true;
      retireMethod = phase;
      messages.clear();
      final result = await actions().act({
        'doc': 'page',
        'ref': 'opaque',
        'action': 'click',
      });
      expect(
        result['code'],
        phase == 'recheckInput' ? 'STALE_REF' : 'TIMEOUT',
        reason: phase,
      );
      expect(
        messages,
        hasLength(phase == 'recheckInput' ? 0 : 3),
        reason: phase,
      );
    });
  }
}

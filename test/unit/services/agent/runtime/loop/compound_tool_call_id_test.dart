// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/loop/compound_tool_call_id.dart';

void main() {
  test('every owned suffix uses the same strict parent grammar', () {
    for (final suffix in [
      'rpc:1',
      'native:0',
      'output:2',
      'native:0:output:2',
    ]) {
      expect(CompoundToolCallId.belongsTo('cell:$suffix', 'cell'), true);
    }
    for (final id in [
      'other:output:1',
      'cell-other',
      'cell:output:secret',
      'cell:unknown:1',
      'cell:output:1suffix',
      'cell:rpc:1:foreign:2',
    ]) {
      expect(CompoundToolCallId.belongsTo(id, 'cell'), false, reason: id);
    }
  });
  test('code parent preserves the native entry and opaque parent IDs', () {
    expect(
      CompoundToolCallId.codeParent('cell:native:0:output:1'),
      'cell:native:0',
    );
    expect(CompoundToolCallId.codeParent('cell:rpc:1'), 'cell');
    expect(CompoundToolCallId.codeParent('cell:native:0'), null);
    expect(CompoundToolCallId.codeParent('cell:output:no'), null);
    expect(CompoundToolCallId.isCodeChildOf('other:output:1', 'cell'), false);
  });
}

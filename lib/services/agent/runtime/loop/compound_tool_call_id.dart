// SPDX-License-Identifier: MIT
/// Internal child calls use one grammar in both pause lookup and recovery.
/// Unknown suffixes and non-ordinal children never inherit a parent's identity.
abstract final class CompoundToolCallId {
  static final _suffix = RegExp(r'^(?::(?:rpc|native|output):[0-9]+)+$');
  static final _codeChild = RegExp(r':(rpc|output):[0-9]+$');

  static bool belongsTo(String id, String parent) =>
      id == parent ||
      id.startsWith(parent) && _suffix.hasMatch(id.substring(parent.length));

  /// Removes only the final code-owned child. A native entry stays intact.
  static String? codeParent(String id) {
    final match = _codeChild.firstMatch(id);
    return match == null || match.start == 0
        ? null
        : id.substring(0, match.start);
  }

  static bool isOutputChild(String id) =>
      _codeChild.firstMatch(id)?.group(1) == 'output';

  static bool isCodeChildOf(String id, String parent) =>
      codeParent(id) == parent;
}

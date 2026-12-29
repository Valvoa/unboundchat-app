// SPDX-License-Identifier: MIT
import 'hermes_command_catalog.dart';

/// Supported native controls; Branch keeps the current row at the stock pin.
enum HermesNativeControl {
  stop,
  rename,
  branchHere,
  rollbackList,
  rollbackTo,
  modelOverride,
  newConversation,
}

/// Admission is distinct from execution. Timeout means unconfirmed.
enum HermesNativeControlSubmissionState {
  submitted,
  requested,
  unconfirmed,
  failed,
}

/// Builds only the bounded slash-text controls; Stop and new chat are typed.
abstract final class HermesNativeCommandBuilder {
  /// Keep catalog naming/help as the single display source.
  static HermesCommandSpec commandSpec(HermesNativeControl control) {
    final name = switch (control) {
      HermesNativeControl.stop => 'stop',
      HermesNativeControl.rename => 'title',
      HermesNativeControl.branchHere => 'branch',
      HermesNativeControl.rollbackList ||
      HermesNativeControl.rollbackTo => 'rollback',
      HermesNativeControl.modelOverride => 'model',
      HermesNativeControl.newConversation => throw ArgumentError(
        'typed_control',
      ),
    };
    return hermesCommandCatalog.singleWhere((spec) => spec.name == name);
  }

  // Stock /title takes the rest of the line and sanitizes it, so ordinary
  // titles keep quotes, dashes and slashes; only line-breaking text is refused.
  static String rename(String name) =>
      '${commandSpec(HermesNativeControl.rename).literal} ${_title(name)}';
  static String branchHere(String name) =>
      '${commandSpec(HermesNativeControl.branchHere).literal} --here ${_free(name, title: true)}';
  static String rollbackList() =>
      commandSpec(HermesNativeControl.rollbackList).literal;
  static String rollbackTo(String checkpoint) {
    if (checkpoint.length > 64 ||
        !RegExp(r'^(?:[1-9][0-9]*|[a-fA-F0-9]{4,64})$').hasMatch(checkpoint)) {
      throw ArgumentError('invalid_checkpoint');
    }
    return '${commandSpec(HermesNativeControl.rollbackTo).literal} $checkpoint';
  }

  static String modelOverride(String model, {String? provider}) {
    final modelName = _free(model, token: true);
    final providerFlag = provider == null
        ? ''
        : ' --provider ${_free(provider, token: true)}';
    return '${commandSpec(HermesNativeControl.modelOverride).literal} $modelName$providerFlag --session';
  }

  static String _title(String value) {
    if (value.isEmpty ||
        value.trim() != value ||
        value.runes.length > 120 ||
        value.runes.any(_isLineBreakingOrControl)) {
      throw ArgumentError('invalid_command_argument');
    }
    return value;
  }

  static bool _isLineBreakingOrControl(int p) =>
      p <= 0x1f ||
      p >= 0x7f && p <= 0x9f ||
      p == 0x2028 ||
      p == 0x2029 ||
      p >= 0xd800 && p <= 0xdfff;

  static String _free(String value, {bool token = false, bool title = false}) {
    final max = title ? 120 : 200;
    // Hermes uses whitespace splitting, not shell quoting. Reject flag/command
    // tokens and shell-looking separators instead of attempting escaping.
    if (value.isEmpty ||
        value.trim() != value ||
        value.runes.length > max ||
        value.runes.any(_isLineBreakingOrControl) ||
        RegExp(r'''[;|&`$<>\\"']''').hasMatch(value) ||
        value
            .split(RegExp(r'\s+'))
            .any((part) => part.startsWith('-') || part.startsWith('/')) ||
        token && RegExp(r'\s').hasMatch(value)) {
      throw ArgumentError('invalid_command_argument');
    }
    return value;
  }
}

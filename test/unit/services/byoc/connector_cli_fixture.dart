// SPDX-License-Identifier: MIT
// Read-only source: connector/ (p6 worktree)
// src/cli/args.ts git blob 0dbe46fe154dbafe9bdc5f67b7fd3cbe1c58389d
// src/cli/main.ts git blob a0bb4dec1fd71f75fe0bc590315d0c6cfef86358
// src/cli/config.ts git blob 6100bb09d4dd2c8e93874afd7d9e3d27df2dcc90
// src/cli/install.ts git blob 337fea680650dc087bd2fe1295c120277309dc42
// packaging/install.sh git blob 1a5673fdece3b1b7674d26fe1a7b07bdf6d1d57b
// src/e2e/pairing.ts git blob b8f3b4e23e982acd7ddc157ab9b29597faabd50c
// src/e2e/runtime.ts git blob 36161eae7e02ebdf2be56af9a83f5c0c979a827e
// Pinned from the parser, including command-specific restrictions. Update only
// after reading that source again; tests must not depend on a sibling worktree.
const connectorValueFlags = {
  '--config',
  '--listen',
  '--data-dir',
  '-n',
  '--kind',
  '--url',
  '--boot-pair',
};
const connectorSwitchFlags = {
  '--allow-remote',
  '--system',
  '--user',
  '--dry-run',
  '--json',
  '--dev-plaintext',
  '--automatic',
  '--no-auto-update',
};
const connectorCommands = {
  'serve',
  'install',
  'bindings',
  'pair',
  'status',
  'logs',
  'doctor',
  'update',
  'version',
  'help',
};
const connectorAliases = {
  '--serve': 'serve',
  '--help': 'help',
  '-h': 'help',
  '--version': 'version',
};
const connectorConfigPath =
    '/home/unbound/.config/unbound-connector/config.json';
const connectorDataPath = '/home/unbound/.local/share/unbound-connector';

/// Reject the old invented flags AND invalid operands, such as --user unbound.
bool matchesConnectorParser(List<String> argv) {
  final words = <String>[];
  final flags = <String>{};
  final values = <String, String>{};
  for (var i = 0; i < argv.length; i++) {
    final word = connectorAliases[argv[i]] ?? argv[i];
    if (!word.startsWith('-')) {
      words.add(word);
      continue;
    }
    if (!connectorValueFlags.contains(word) &&
        !connectorSwitchFlags.contains(word)) {
      return false;
    }
    if (!flags.add(word)) return false;
    if (connectorValueFlags.contains(word)) {
      if (++i >= argv.length || argv[i].startsWith('--')) return false;
      values[word] = argv[i];
    }
  }
  final command = words.isEmpty ? 'help' : words.removeAt(0);
  if (!connectorCommands.contains(command)) return false;
  if (flags.contains('--boot-pair') &&
      (command != 'serve' || flags.contains('--dev-plaintext'))) {
    return false;
  }
  if (flags.contains('--dev-plaintext') && command != 'serve') return false;
  if (flags.contains('--user') && flags.contains('--system')) return false;
  if (flags.contains('--automatic') && command != 'update') return false;
  if (flags.contains('--no-auto-update') && command != 'install') return false;
  if (flags.contains('--dry-run') && command != 'install') return false;
  if (flags.intersection({'--user', '--system'}).isNotEmpty &&
      !{'install', 'update'}.contains(command)) {
    return false;
  }
  if (flags.contains('--json') && command != 'status') return false;
  if (flags.contains('-n')) {
    final lines = int.tryParse(values['-n']!);
    if (command != 'logs' || lines == null || lines < 1 || lines > 10000) {
      return false;
    }
  }
  if (values.containsKey('--kind') &&
      !{'hermes', 'openclaw'}.contains(values['--kind'])) {
    return false;
  }
  if (command != 'bindings') {
    return words.isEmpty &&
        !flags.contains('--kind') &&
        !flags.contains('--url');
  }
  if (words.isEmpty) return false;
  if (words.first == 'add' &&
      values['--kind'] == 'openclaw' &&
      words.length == 1) {
    words.add('openclaw');
  }
  if (flags.intersection({'--kind', '--url'}).isNotEmpty &&
      words.first != 'add') {
    return false;
  }
  if (flags.contains('--url') && values['--kind'] != 'openclaw') return false;
  if (values['--kind'] == 'openclaw' && !flags.contains('--url')) return false;
  if (words.first == 'list') return words.length == 1;
  return {'add', 'remove', 'mcp'}.contains(words.first) &&
      words.length == 2 &&
      words[1].isNotEmpty &&
      !RegExp(r'[\x00-\x1f\x7f]').hasMatch(words[1]);
}

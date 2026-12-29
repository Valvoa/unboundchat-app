// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

void main() {
  // In Portuguese 0 belongs to the plural category "one", and gen-l10n maps
  // both `=1{...}` and `one{...}` to it. Without an `=0` branch a count of 0
  // is shown with the one-text, e.g. "1 conflito encontrado".
  test('generated Portuguese plurals render a count of zero', () async {
    final pt = await AppLocalizations.delegate.load(const Locale('pt'));

    expect(pt.conversationCount(0), 'Nenhuma conversa');
    expect(pt.conflictsFound(0), '0 conflitos encontrados');
    expect(pt.conflictsResolved(0), '0 conflitos resolvidos');
    expect(pt.syncCloudStats(0, 0), '0 conversas, 0 mensagens');
    expect(pt.conflictsFound(1), '1 conflito encontrado');
    expect(pt.syncCloudStats(1, 2), '1 conversa, 2 mensagens');
  });
}

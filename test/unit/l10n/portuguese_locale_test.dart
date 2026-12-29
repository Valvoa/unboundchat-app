// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations_pt.dart';

void main() {
  test('Portuguese catalog consistently uses Brazilian terminology', () {
    final catalog =
        jsonDecode(File('lib/l10n/app_pt.arb').readAsStringSync())
            as Map<String, dynamic>;
    final europeanTerms = RegExp(
      r'\b(ficheir\w*|câmara\w*|introduz\w*|encript\w*|utilizador\w*|'
      r'ecrã\w*|telemóve\w*|partilh\w*|registo\w*|registam|'
      r'subscri\w*|definições|autocarro\w*|carateres|anónim\w*)\b',
      caseSensitive: false,
      unicode: true,
    );

    for (final entry in catalog.entries) {
      if (entry.key.startsWith('@') || entry.value is! String) continue;
      expect(
        europeanTerms.allMatches(entry.value as String).map((m) => m[0]),
        isEmpty,
        reason: entry.key,
      );
    }
  });

  test(
    'generated Portuguese uses Brazilian copy and preserves ICU arguments',
    () {
      final pt = AppLocalizationsPt();

      expect(pt.save, 'Salvar');
      expect(pt.files, 'Arquivos');
      expect(pt.camera, 'Câmera');
      expect(pt.hermesModeEncryptedChoiceTitle, 'Criptografado');
      expect(pt.hermesChannelNameRequired, 'Digite um nome para o canal.');
      expect(
        pt.agentBrowserUploadFileNameLabel('notas.txt'),
        'Nome do arquivo: notas.txt',
      );
      expect(pt.runtimeHomeFileCount(1), '1 arquivo');
      expect(pt.runtimeHomeFileCount(3), '3 arquivos');
      expect(pt.conversationIconName('file_text'), 'Arquivo de texto');
      expect(pt.conversationIconName('camera'), 'Câmera');
      expect(pt.conversationIconName('unknown'), 'Ícone');
    },
  );
}

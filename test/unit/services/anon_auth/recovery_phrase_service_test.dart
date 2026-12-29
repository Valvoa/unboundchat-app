// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/anon_auth/recovery_phrase_service.dart';

void main() {
  late RecoveryPhraseService service;

  setUp(() {
    service = RecoveryPhraseService();
  });

  group('RecoveryPhraseService', () {
    group('generatePhrase', () {
      test('generates exactly 12 words', () {
        final phrase = service.generatePhrase();
        expect(phrase.length, 12);
      });

      test('all words are valid BIP39 words', () {
        final phrase = service.generatePhrase();
        for (final word in phrase) {
          expect(
            service.isValidWord(word),
            isTrue,
            reason: '"$word" should be a valid BIP39 word',
          );
        }
      });

      test('generated phrase passes validation', () {
        final phrase = service.generatePhrase();
        expect(service.validatePhrase(phrase), isTrue);
      });

      test('two generated phrases are different', () {
        final a = service.generatePhrase();
        final b = service.generatePhrase();
        expect(a.join(' '), isNot(equals(b.join(' '))));
      });
    });

    group('validatePhrase', () {
      test('validates a correctly generated phrase', () {
        final phrase = service.generatePhrase();
        expect(service.validatePhrase(phrase), isTrue);
      });

      test('rejects wrong word count (11 words)', () {
        final phrase = service.generatePhrase();
        expect(service.validatePhrase(phrase.sublist(0, 11)), isFalse);
      });

      test('rejects wrong word count (13 words)', () {
        final phrase = service.generatePhrase();
        expect(service.validatePhrase([...phrase, 'abandon']), isFalse);
      });

      test('rejects invalid words', () {
        final phrase = List.filled(12, 'xyznotaword');
        expect(service.validatePhrase(phrase), isFalse);
      });

      test('rejects bad checksum', () {
        // Deterministic bad-checksum phrase: the canonical all-zero-entropy
        // mnemonic is "abandon" x11 + "about", so twelve "abandon" words are
        // all valid BIP39 words but carry an invalid checksum. (The previous
        // version mutated a random phrase's last word, which still produced a
        // valid checksum ~1/16 of the time — a real flake that reddened CI.)
        final phrase = List.filled(12, 'abandon');
        expect(service.validatePhrase(phrase), isFalse);
      });

      test('handles case insensitivity', () {
        final phrase = service.generatePhrase();
        final upper = phrase.map((w) => w.toUpperCase()).toList();
        expect(service.validatePhrase(upper), isTrue);
      });

      test('handles whitespace in words', () {
        final phrase = service.generatePhrase();
        final padded = phrase.map((w) => '  $w  ').toList();
        expect(service.validatePhrase(padded), isTrue);
      });
    });

    group('isValidWord', () {
      test('recognizes valid BIP39 words', () {
        expect(service.isValidWord('abandon'), isTrue);
        expect(service.isValidWord('zoo'), isTrue);
        expect(service.isValidWord('ability'), isTrue);
      });

      test('rejects invalid words', () {
        expect(service.isValidWord('notaword'), isFalse);
        expect(service.isValidWord(''), isFalse);
      });

      test('case insensitive', () {
        expect(service.isValidWord('ABANDON'), isTrue);
        expect(service.isValidWord('Abandon'), isTrue);
      });
    });

    group('getSuggestions', () {
      test('returns suggestions for valid prefix', () {
        final suggestions = service.getSuggestions('ab');
        expect(suggestions, isNotEmpty);
        for (final s in suggestions) {
          expect(s.startsWith('ab'), isTrue);
        }
      });

      test('respects limit', () {
        final suggestions = service.getSuggestions('a', limit: 3);
        expect(suggestions.length, lessThanOrEqualTo(3));
      });

      test('returns empty for empty prefix', () {
        expect(service.getSuggestions(''), isEmpty);
      });

      test('returns empty for nonexistent prefix', () {
        expect(service.getSuggestions('zzzzz'), isEmpty);
      });
    });

    group('normalizePhrase', () {
      test('produces lowercase space-separated string', () {
        final result = service.normalizePhrase(['HELLO', '  World  ']);
        expect(result, 'hello world');
      });
    });

    group('parsePhrase', () {
      test('parses space-separated input', () {
        final words = service.parsePhrase('one two three');
        expect(words, ['one', 'two', 'three']);
      });

      test('parses comma-separated input', () {
        final words = service.parsePhrase('one,two,three');
        expect(words, ['one', 'two', 'three']);
      });

      test('parses mixed separators', () {
        final words = service.parsePhrase('one, two\nthree\tfour');
        expect(words, ['one', 'two', 'three', 'four']);
      });

      test('converts to lowercase', () {
        final words = service.parsePhrase('HELLO World');
        expect(words, ['hello', 'world']);
      });

      test('handles empty input', () {
        expect(service.parsePhrase(''), isEmpty);
      });
    });

    group('getWordIndex', () {
      test('returns valid index for known word', () {
        final idx = service.getWordIndex('abandon');
        expect(idx, greaterThanOrEqualTo(0));
      });

      test('returns -1 for unknown word', () {
        expect(service.getWordIndex('notaword'), -1);
      });
    });
  });
}

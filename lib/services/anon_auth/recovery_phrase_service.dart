// SPDX-License-Identifier: MIT
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'bip39_wordlist.dart';

/// Service for generating, validating, and normalizing BIP39 recovery phrases.
///
/// A 12-word phrase provides 128 bits of entropy, which is cryptographically
/// secure against brute-force attacks (2^128 possible combinations).
class RecoveryPhraseService {
  /// Number of words in a recovery phrase
  static const int wordCount = 12;

  /// Bits of entropy (128 bits = 12 words with 4-bit checksum)
  static const int entropyBits = 128;

  /// Bits per word in BIP39 (2048 words = 11 bits)
  static const int bitsPerWord = 11;

  /// Generate a cryptographically secure 12-word recovery phrase.
  ///
  /// Uses [Random.secure] to generate 128 bits of entropy, then computes
  /// a 4-bit SHA-256 checksum to create a valid BIP39 mnemonic.
  List<String> generatePhrase() {
    // Generate 128 bits (16 bytes) of secure random entropy
    final random = Random.secure();
    final entropy = Uint8List(entropyBits ~/ 8);
    for (var i = 0; i < entropy.length; i++) {
      entropy[i] = random.nextInt(256);
    }

    return _entropyToMnemonic(entropy);
  }

  /// Convert entropy bytes to a mnemonic phrase.
  ///
  /// Implements BIP39 spec: entropy + checksum bits are split into
  /// 11-bit chunks, each mapping to a word in the wordlist.
  List<String> _entropyToMnemonic(Uint8List entropy) {
    // Calculate checksum: first (entropy_bits / 32) bits of SHA256(entropy)
    const checksumBits = entropyBits ~/ 32; // 4 bits for 128-bit entropy
    final hash = sha256.convert(entropy);
    final checksumByte = hash.bytes[0];

    // Convert entropy to binary string
    final entropyBinary = entropy
        .map((byte) => byte.toRadixString(2).padLeft(8, '0'))
        .join();

    // Add checksum bits (first 4 bits of hash)
    final checksumBinary = checksumByte
        .toRadixString(2)
        .padLeft(8, '0')
        .substring(0, checksumBits);
    final combinedBinary = entropyBinary + checksumBinary;

    // Split into 11-bit chunks and map to words
    final words = <String>[];
    for (var i = 0; i < wordCount; i++) {
      final start = i * bitsPerWord;
      final end = start + bitsPerWord;
      final binaryChunk = combinedBinary.substring(start, end);
      final wordIndex = int.parse(binaryChunk, radix: 2);
      words.add(bip39EnglishWordlist[wordIndex]);
    }

    return words;
  }

  /// Validate a recovery phrase for correct format and checksum.
  ///
  /// Returns `true` if:
  /// - Phrase has exactly 12 words
  /// - All words are in the BIP39 wordlist
  /// - Checksum is valid (derived from entropy)
  bool validatePhrase(List<String> words) {
    // Check word count
    if (words.length != wordCount) {
      return false;
    }

    // Normalize and validate each word exists in wordlist
    final normalizedWords = words.map((w) => w.trim().toLowerCase()).toList();
    final wordIndices = <int>[];

    for (final word in normalizedWords) {
      final index = bip39EnglishWordlist.indexOf(word);
      if (index == -1) {
        return false; // Word not in wordlist
      }
      wordIndices.add(index);
    }

    // Convert word indices back to binary
    final binaryString = wordIndices
        .map((index) => index.toRadixString(2).padLeft(bitsPerWord, '0'))
        .join();

    // Split into entropy (128 bits) and checksum (4 bits)
    final entropyBinary = binaryString.substring(0, entropyBits);
    final checksumBinary = binaryString.substring(entropyBits);

    // Convert entropy binary back to bytes
    final entropy = Uint8List(entropyBits ~/ 8);
    for (var i = 0; i < entropy.length; i++) {
      entropy[i] = int.parse(
        entropyBinary.substring(i * 8, (i + 1) * 8),
        radix: 2,
      );
    }

    // Calculate expected checksum
    final hash = sha256.convert(entropy);
    final expectedChecksumByte = hash.bytes[0];
    const checksumBits = entropyBits ~/ 32;
    final expectedChecksum = expectedChecksumByte
        .toRadixString(2)
        .padLeft(8, '0')
        .substring(0, checksumBits);

    // Compare checksums
    return checksumBinary == expectedChecksum;
  }

  /// Check if a single word is valid (exists in the BIP39 wordlist).
  bool isValidWord(String word) {
    return bip39EnglishWordlist.contains(word.trim().toLowerCase());
  }

  /// Get word suggestions for autocomplete.
  ///
  /// Returns up to [limit] words that start with [prefix].
  List<String> getSuggestions(String prefix, {int limit = 5}) {
    if (prefix.isEmpty) return [];

    final lowerPrefix = prefix.toLowerCase();
    return bip39EnglishWordlist
        .where((word) => word.startsWith(lowerPrefix))
        .take(limit)
        .toList();
  }

  /// Normalize a phrase to a canonical format.
  ///
  /// - Converts to lowercase
  /// - Trims whitespace from each word
  /// - Joins with single spaces
  String normalizePhrase(List<String> words) {
    return words.map((w) => w.trim().toLowerCase()).join(' ');
  }

  /// Parse a string into a list of words.
  ///
  /// Handles various input formats:
  /// - Space-separated
  /// - Comma-separated
  /// - Newline-separated
  /// - Mixed separators
  List<String> parsePhrase(String input) {
    return input
        .replaceAll(RegExp(r'[,\n\r\t]+'), ' ')
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .map((w) => w.toLowerCase())
        .toList();
  }

  /// Get the index of a word in the wordlist, or -1 if not found.
  int getWordIndex(String word) {
    return bip39EnglishWordlist.indexOf(word.trim().toLowerCase());
  }
}

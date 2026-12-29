// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'anon_credential_service.dart';
import 'recovery_phrase_service.dart';

/// Provider for RecoveryPhraseService
///
/// Singleton service for generating, validating, and normalizing
/// BIP39 recovery phrases.
final recoveryPhraseServiceProvider = Provider<RecoveryPhraseService>((ref) {
  return RecoveryPhraseService();
});

/// Provider for AnonCredentialService
///
/// Singleton service for deriving authentication credentials
/// from recovery phrases using PBKDF2.
final anonCredentialServiceProvider = Provider<AnonCredentialService>((ref) {
  return AnonCredentialService();
});

/// State class for anonymous account creation flow
class AnonAccountCreationState {
  /// The generated recovery phrase (null if not yet generated)
  final List<String>? phrase;

  /// Whether the user has confirmed backing up the phrase
  final bool phraseConfirmed;

  /// Whether account creation is in progress
  final bool isCreating;

  /// Error message if creation failed
  final String? error;

  const AnonAccountCreationState({
    this.phrase,
    this.phraseConfirmed = false,
    this.isCreating = false,
    this.error,
  });

  AnonAccountCreationState copyWith({
    List<String>? phrase,
    bool? phraseConfirmed,
    bool? isCreating,
    String? error,
  }) {
    return AnonAccountCreationState(
      phrase: phrase ?? this.phrase,
      phraseConfirmed: phraseConfirmed ?? this.phraseConfirmed,
      isCreating: isCreating ?? this.isCreating,
      error: error,
    );
  }
}

/// A credential derivation started for one normalized phrase.
final class _CredentialPrefetch {
  _CredentialPrefetch(this.normalizedPhrase, this.credentials);

  final String normalizedPhrase;
  final Future<AnonCredentials> credentials;
  bool failed = false;
}

/// A setup presentation ended before it could dispatch account creation.
final class AnonAccountSetupCancelled implements Exception {
  /// Creates a content-free presentation cancellation.
  const AnonAccountSetupCancelled();
  @override
  String toString() => 'Anonymous setup presentation ended';
}

/// Exact presentation authority, independently cancellable during derivation.
final class AnonAccountSetupPresentation {
  AnonAccountSetupPresentation._(this._isCurrent);
  final bool Function() _isCurrent;
  final Completer<void> _closed = Completer<void>();

  /// Whether this presentation may still publish credentials or dispatch auth.
  bool get isCurrent => !_closed.isCompleted && _isCurrent();

  void _requireCurrent() {
    if (!isCurrent) throw const AnonAccountSetupCancelled();
  }

  void _end() {
    if (!_closed.isCompleted) _closed.complete();
  }
}

/// Notifier for managing anonymous account creation state
class AnonAccountCreationNotifier extends Notifier<AnonAccountCreationState> {
  late RecoveryPhraseService _phraseService;
  late AnonCredentialService _credentialService;
  _CredentialPrefetch? _credentialPrefetch;
  AnonAccountSetupPresentation? _presentation;
  int _presentationRevision = 0;

  @override
  AnonAccountCreationState build() {
    _phraseService = ref.watch(recoveryPhraseServiceProvider);
    _credentialService = ref.watch(anonCredentialServiceProvider);
    _credentialPrefetch = null;
    _presentation?._end();
    _presentation = null;
    _presentationRevision++;
    ref.onDispose(() {
      _presentation?._end();
      _presentation = null;
      _credentialPrefetch = null;
      _presentationRevision++;
    });
    return const AnonAccountCreationState();
  }

  /// Starts one presentation without allowing a retired screen to clear it.
  AnonAccountSetupPresentation beginPresentation() {
    _presentation?._end();
    _credentialPrefetch = null;
    _presentationRevision++;
    late final AnonAccountSetupPresentation owner;
    owner = AnonAccountSetupPresentation._(
      () => identical(_presentation, owner) && ref.mounted,
    );
    _presentation = owner;
    return owner;
  }

  /// Immediately withdraws credentials and clears displayed phrase outside the
  /// widget-disposal callback, where Riverpod forbids synchronous state writes.
  void endPresentation(AnonAccountSetupPresentation owner) {
    if (!identical(_presentation, owner)) return;
    owner._end();
    _presentation = null;
    _credentialPrefetch = null;
    final revision = ++_presentationRevision;
    scheduleMicrotask(() {
      if (ref.mounted &&
          _presentation == null &&
          _presentationRevision == revision) {
        state = const AnonAccountCreationState();
      }
    });
  }

  /// Starts the deliberately slow PBKDF2 derivation while the user is still
  /// reading and verifying the phrase, so Confirm does not wait for it.
  void _prefetchCredentials(List<String> phrase) {
    final normalized = _phraseService.normalizePhrase(phrase);
    final prefetch = _CredentialPrefetch(
      normalized,
      _credentialService.deriveCredentials(normalized),
    );
    _credentialPrefetch = prefetch;
    AppLogger.instance.event(
      LogEvents.authAnonymousCredentialsObserved,
      fields: {'phase': LogValue.token('prefetch_started')},
    );
    unawaited(
      prefetch.credentials.then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          // Confirm re-derives instead of reusing a failed attempt.
          prefetch.failed = true;
          if (identical(_credentialPrefetch, prefetch)) {
            _credentialPrefetch = null;
          }
          AppLogger.instance.event(
            LogEvents.authAnonymousCredentialsFailed,
            fields: {'reason': LogValue.token('prefetch_failed')},
            error: error,
            stackTrace: stackTrace,
          );
        },
      ),
    );
  }

  /// Credentials for [phrase], reusing the derivation started when the phrase
  /// was generated when it belongs to the same phrase and has not failed.
  ///
  /// Reads its services through [ref] rather than the fields cached by
  /// [build], so a subclass that replaces [build] can still derive.
  Future<AnonCredentials> credentialsFor(
    List<String> phrase, {
    AnonAccountSetupPresentation? presentation,
  }) {
    presentation?._requireCurrent();
    final normalized = ref
        .read(recoveryPhraseServiceProvider)
        .normalizePhrase(phrase);
    final prefetch = _credentialPrefetch;
    final reuse =
        prefetch != null &&
        !prefetch.failed &&
        prefetch.normalizedPhrase == normalized;
    AppLogger.instance.event(
      LogEvents.authAnonymousCredentialsObserved,
      fields: {'phase': LogValue.token(reuse ? 'prefetch_reused' : 'derive')},
    );
    final source = reuse
        ? prefetch.credentials
        : ref.read(anonCredentialServiceProvider).deriveCredentials(normalized);
    if (presentation == null) return source;
    // Future.any observes the real derivation even after presentation closure;
    // a late error cannot become unhandled or re-populate provider state.
    return Future.any<AnonCredentials>([
      source.then((credentials) {
        presentation._requireCurrent();
        return credentials;
      }),
      presentation._closed.future.then((_) {
        throw const AnonAccountSetupCancelled();
      }),
    ]);
  }

  /// Generate a new recovery phrase
  void generatePhrase() {
    AppLogger.instance.event(
      LogEvents.authRecoveryPhraseGenerationObserved,
      fields: {'phase': LogValue.token('started')},
    );
    final phrase = _phraseService.generatePhrase();
    AppLogger.instance.event(
      LogEvents.authRecoveryPhraseGenerationObserved,
      fields: {
        'phase': LogValue.token('generated'),
        'wordCount': LogValue.count(phrase.length),
      },
    );
    state = state.copyWith(phrase: phrase, phraseConfirmed: false, error: null);
    AppLogger.instance.event(
      LogEvents.authAnonymousCreationStateObserved,
      fields: {
        'action': LogValue.token('phrase_updated'),
        'phrasePresent': LogValue.flag(state.phrase != null),
      },
    );
    _prefetchCredentials(phrase);
  }

  /// Mark the phrase as confirmed by the user
  void confirmPhrase() {
    AppLogger.instance.event(LogEvents.authRecoveryPhraseConfirmationObserved);
    state = state.copyWith(phraseConfirmed: true);
  }

  /// Get derived credentials for the current phrase
  Future<AnonCredentials?> getCredentials() async {
    AppLogger.instance.event(
      LogEvents.authAnonymousCredentialsObserved,
      fields: {
        'phase': LogValue.token('requested'),
        'phrasePresent': LogValue.flag(state.phrase != null),
        if (state.phrase case final phrase?)
          'wordCount': LogValue.count(phrase.length),
      },
    );

    if (state.phrase == null) {
      AppLogger.instance.event(
        LogEvents.authAnonymousCredentialsFailed,
        fields: {'reason': LogValue.token('phrase_missing')},
      );
      return null;
    }

    return credentialsFor(state.phrase!);
  }

  /// Set error state
  void setError(String error) {
    AppLogger.instance.event(
      LogEvents.authAnonymousCreationStateObserved,
      fields: {
        'action': LogValue.token('set_error'),
        'errorLength': LogValue.count(error.length),
      },
    );
    state = state.copyWith(error: error, isCreating: false);
  }

  /// Set creating state
  void setCreating(bool creating) {
    AppLogger.instance.event(
      LogEvents.authAnonymousCreationStateObserved,
      fields: {
        'action': LogValue.token('set_creating'),
        'creating': LogValue.flag(creating),
      },
    );
    state = state.copyWith(isCreating: creating);
  }

  /// Reset the state
  void reset() {
    _presentation?._end();
    _presentation = null;
    _presentationRevision++;
    AppLogger.instance.event(
      LogEvents.authAnonymousCreationStateObserved,
      fields: {'action': LogValue.token('reset_started')},
    );
    state = const AnonAccountCreationState();
    _credentialPrefetch = null;
    AppLogger.instance.event(
      LogEvents.authAnonymousCreationStateObserved,
      fields: {
        'action': LogValue.token('reset_complete'),
        'phrasePresent': LogValue.flag(state.phrase != null),
      },
    );
  }
}

/// Provider for anonymous account creation state
final anonAccountCreationProvider =
    NotifierProvider<AnonAccountCreationNotifier, AnonAccountCreationState>(
      AnonAccountCreationNotifier.new,
    );

/// State class for anonymous account recovery flow
class AnonAccountRecoveryState {
  /// The entered recovery phrase words
  final List<String> words;

  /// Validation status for each word (true = valid, false = invalid, null = not checked)
  final List<bool?> wordValidation;

  /// Whether the phrase is valid (all words valid + checksum passes)
  final bool isValid;

  /// A paste was rejected without replacing the current editable words.
  final bool hasExcessWords;

  /// Whether recovery is in progress
  final bool isRecovering;

  /// Error message if recovery failed
  final String? error;

  const AnonAccountRecoveryState({
    this.words = const ['', '', '', '', '', '', '', '', '', '', '', ''],
    this.wordValidation = const [
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
    ],
    this.isValid = false,
    this.hasExcessWords = false,
    this.isRecovering = false,
    this.error,
  });

  AnonAccountRecoveryState copyWith({
    List<String>? words,
    List<bool?>? wordValidation,
    bool? isValid,
    bool? hasExcessWords,
    bool? isRecovering,
    String? error,
  }) {
    return AnonAccountRecoveryState(
      words: words ?? this.words,
      wordValidation: wordValidation ?? this.wordValidation,
      isValid: isValid ?? this.isValid,
      hasExcessWords: hasExcessWords ?? this.hasExcessWords,
      isRecovering: isRecovering ?? this.isRecovering,
      error: error,
    );
  }
}

/// Notifier for managing anonymous account recovery state
class AnonAccountRecoveryNotifier extends Notifier<AnonAccountRecoveryState> {
  late RecoveryPhraseService _phraseService;
  late AnonCredentialService _credentialService;

  @override
  AnonAccountRecoveryState build() {
    _phraseService = ref.watch(recoveryPhraseServiceProvider);
    _credentialService = ref.watch(anonCredentialServiceProvider);
    return const AnonAccountRecoveryState();
  }

  /// Update a word at the given index
  void updateWord(int index, String word) {
    if (index < 0 || index >= 12) return;

    final newWords = List<String>.from(state.words);
    newWords[index] = word.toLowerCase().trim();

    final newValidation = List<bool?>.from(state.wordValidation);
    if (word.isEmpty) {
      newValidation[index] = null;
    } else {
      newValidation[index] = _phraseService.isValidWord(word);
    }

    // Check full phrase validity if all words are filled
    final allFilled = newWords.every((w) => w.isNotEmpty);
    final allWordsValid = newValidation.every((v) => v == true);
    final isValid =
        allFilled && allWordsValid && _phraseService.validatePhrase(newWords);

    if (allFilled && !isValid) {
      _logInputFailure(
        'edit',
        allWordsValid ? 'invalid_checksum' : 'invalid_word',
        newWords.length,
      );
    }

    state = state.copyWith(
      hasExcessWords: false,
      words: newWords,
      wordValidation: newValidation,
      isValid: isValid,
      error: null,
    );
  }

  /// Parse and set all words from a pasted string
  void pastePhrase(String input) {
    final parsed = _phraseService.parsePhrase(input);

    // Never turn a longer mnemonic into a different, valid account's prefix.
    if (parsed.length > RecoveryPhraseService.wordCount) {
      _logInputFailure('paste', 'excess_words', parsed.length);
      state = state.copyWith(isValid: false, hasExcessWords: true, error: null);
      return;
    }

    // Partial phrases remain editable; only missing words are padded.
    final words = List<String>.filled(12, '');
    for (var i = 0; i < 12 && i < parsed.length; i++) {
      words[i] = parsed[i];
    }

    // Validate each word
    final validation = words.map((w) {
      if (w.isEmpty) return null;
      return _phraseService.isValidWord(w);
    }).toList();

    // Check full phrase validity
    final allFilled = words.every((w) => w.isNotEmpty);
    final allWordsValid = validation.every((v) => v == true);
    final isValid =
        allFilled && allWordsValid && _phraseService.validatePhrase(words);

    if (!isValid) {
      _logInputFailure(
        'paste',
        parsed.isEmpty
            ? 'empty_phrase'
            : parsed.length < RecoveryPhraseService.wordCount
            ? 'missing_words'
            : !allWordsValid
            ? 'invalid_word'
            : 'invalid_checksum',
        parsed.length,
      );
    }

    state = state.copyWith(
      hasExcessWords: false,
      words: words,
      wordValidation: validation,
      isValid: isValid,
      error: null,
    );
  }

  void _logInputFailure(String phase, String reason, int wordCount) {
    AppLogger.instance.event(
      LogEvents.authAccountRecoveryFailed,
      fields: {
        'phase': LogValue.token(phase),
        'reason': LogValue.token(reason),
        'wordCount': LogValue.count(wordCount),
        'errorRuntimeType': LogValue.errorType(ArgumentError()),
        'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidArgument),
      },
    );
  }

  /// Get derived credentials for the current phrase
  Future<AnonCredentials?> getCredentials() async {
    if (!state.isValid) return null;

    final normalized = _phraseService.normalizePhrase(state.words);
    return _credentialService.deriveCredentials(normalized);
  }

  /// Get word suggestions for autocomplete
  List<String> getSuggestions(String prefix) {
    return _phraseService.getSuggestions(prefix);
  }

  /// Set error state
  void setError(String error) {
    state = state.copyWith(error: error, isRecovering: false);
  }

  /// Set recovering state
  void setRecovering(bool recovering) {
    state = state.copyWith(isRecovering: recovering);
  }

  /// Reset the state
  void reset() {
    state = const AnonAccountRecoveryState();
  }
}

/// Provider for anonymous account recovery state
final anonAccountRecoveryProvider =
    NotifierProvider<AnonAccountRecoveryNotifier, AnonAccountRecoveryState>(
      AnonAccountRecoveryNotifier.new,
    );

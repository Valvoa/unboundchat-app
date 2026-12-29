// SPDX-License-Identifier: MIT
part of 'rich_clipboard_service.dart';

/// Implement only with native ownership captured in the same atomic write.
/// A get-then-set wrapper is not a qualifying implementation: the conditional
/// clear must exclude other writers while comparing and clearing ownership.
abstract interface class RecoveryClipboardOwnershipBackend {
  Future<RecoveryClipboardWriteReceipt> writeOwnedText(String text);
  Future<bool> compareAndClear(Object ownership);
}

/// The mechanism attached to the exact successful copy, never a global clear.
enum RecoveryClipboardExpiryKind {
  unsupported,
  conditionalTimer,
  nativeConditionalTimer,
  systemItemExpiry,
}

/// A backend returns unsupported before writing, or a settled exact-copy receipt.
final class RecoveryClipboardWriteReceipt {
  const RecoveryClipboardWriteReceipt.unsupported()
    : ownership = null,
      expiryKind = RecoveryClipboardExpiryKind.unsupported;

  RecoveryClipboardWriteReceipt.owned(
    Object owner,
    RecoveryClipboardExpiryKind kind,
  ) : ownership = owner,
      expiryKind = kind {
    if (kind == RecoveryClipboardExpiryKind.unsupported) {
      throw ArgumentError('Owned copies require an expiry mechanism');
    }
  }

  final Object? ownership;
  final RecoveryClipboardExpiryKind expiryKind;
}

/// Authority for one successful recovery copy, without retaining its phrase.
final class RecoveryClipboardCopy {
  RecoveryClipboardCopy._(this._backend, this._ownership, this.expiryKind);
  final RecoveryClipboardExpiryKind expiryKind;
  final RecoveryClipboardOwnershipBackend? _backend;
  final Object? _ownership;
  Timer? _expiry;
  bool _retired = false;

  /// Retires only this copy's cleanup; it never mutates the OS clipboard.
  void retire() {
    _retired = true;
    _expiry?.cancel();
    _expiry = null;
    if (identical(_RecoveryClipboardCopies._current, this)) {
      _RecoveryClipboardCopies._current = null;
    }
  }

  Future<void> _expire() async {
    if (_retired || !identical(_RecoveryClipboardCopies._current, this)) return;
    _expiry = null;
    final backend = _backend;
    final ownership = _ownership;
    if (backend == null || ownership == null) return;
    try {
      await backend.compareAndClear(ownership);
    } catch (error, stackTrace) {
      // Failure preserves the clipboard. Never fall back to unconditional set.
      AppLogger.instance.event(
        LogEvents.uiClipboardCopyFailed,
        fields: {'phase': LogValue.token('owned_expiry')},
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      retire();
      if (identical(_RecoveryClipboardCopies._current, this)) {
        _RecoveryClipboardCopies._current = null;
      }
    }
  }
}

abstract final class _RecoveryClipboardCopies {
  static RecoveryClipboardCopy? _current;
  static Future<void>? _writeTail;
  static final _platform = RecoveryClipboardPlatformBackend();

  static Future<RecoveryClipboardCopy?> copy(
    String text,
    RecoveryClipboardOwnershipBackend? backend,
  ) async {
    final previousWrite = _writeTail;
    final release = Completer<void>();
    _writeTail = release.future;
    // Copy calls from separate widgets are serialized; a slow older write
    // cannot finish after and replace a newer copy.
    if (previousWrite != null) await previousWrite;
    _current?.retire();
    _current = null;
    try {
      final actualBackend = backend ?? _platform;
      final receipt = await actualBackend.writeOwnedText(text);
      if (receipt.expiryKind == RecoveryClipboardExpiryKind.unsupported) {
        // Unsupported is resolved before any native sensitive write.
        await Clipboard.setData(ClipboardData(text: text));
        AppLogger.instance.event(
          LogEvents.uiRecoveryClipboardExpiryUnavailable,
          fields: {'reason': LogValue.token('atomic_ownership_unsupported')},
        );
      }
      final copy = RecoveryClipboardCopy._(
        actualBackend,
        receipt.ownership,
        receipt.expiryKind,
      );
      _current = copy;
      if (receipt.expiryKind == RecoveryClipboardExpiryKind.conditionalTimer) {
        copy._expiry = Timer(const Duration(seconds: 60), () {
          unawaited(copy._expire());
        });
      }
      // Native timers and OS item expiry survive caller retirement. Their
      // original native ownership prevents erasing an intervening copy.
      return copy;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiClipboardCopyFailed,
        fields: {
          'phase': LogValue.token('recovery_copy'),
          if (error is _RecoveryClipboardFailure) ...{
            'reason': LogValue.token(error.category),
            if (error.transport case final transport?)
              'operation': LogValue.token(transport),
          },
        },
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    } finally {
      // Retain only unfinished writes. A completed Future retains its origin
      // zone; future copies must not depend on a retired owner's scheduler.
      if (identical(_writeTail, release.future)) _writeTail = null;
      release.complete();
    }
  }
}

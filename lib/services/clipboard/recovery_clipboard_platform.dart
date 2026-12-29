// SPDX-License-Identifier: MIT
part of 'rich_clipboard_service.dart';

/// Default native copy boundary. Unsupported platforms never check then clear.
final class RecoveryClipboardPlatformBackend
    implements RecoveryClipboardOwnershipBackend {
  RecoveryClipboardPlatformBackend({
    MethodChannel channel = const MethodChannel(
      'com.marko.unboundchat/recovery_clipboard',
    ),
    TargetPlatform? platform,
  }) : _channel = channel,
       _platform = platform ?? defaultTargetPlatform;

  final MethodChannel _channel;
  final TargetPlatform _platform;
  bool _unknownWrite = false;

  @override
  Future<RecoveryClipboardWriteReceipt> writeOwnedText(String text) async {
    if (_unknownWrite) {
      throw const _RecoveryClipboardFailure('native_write_unsettled');
    }
    final bytes = utf8.encode(text);
    if (bytes.isEmpty ||
        bytes.length > 8192 ||
        text.runes.any(
          (rune) =>
              rune < 32 || rune == 127 || (rune >= 0xd800 && rune <= 0xdfff),
        )) {
      throw const _RecoveryClipboardFailure('invalid_copy');
    }
    if (kIsWeb ||
        (_platform != TargetPlatform.windows &&
            _platform != TargetPlatform.iOS)) {
      return const RecoveryClipboardWriteReceipt.unsupported();
    }
    final Object? capability;
    try {
      capability = await _channel.invokeMethod<Object?>('capabilities');
      // log-hygiene: ignore _RecoveryClipboardCopies.copy emits uiRecoveryClipboardExpiryUnavailable for unsupported expiry, or uiClipboardCopyFailed if manual copy fails.
    } on MissingPluginException {
      // No write has been dispatched, so the ordinary manual-copy path is safe.
      return const RecoveryClipboardWriteReceipt.unsupported();
    } catch (error) {
      throw _RecoveryClipboardFailure(
        'capability_unavailable',
        transport: _recoveryClipboardTransport(error),
      );
    }
    if (capability is! Map ||
        capability.length != 4 ||
        capability['version'] is! int ||
        capability['version'] != 1 ||
        capability['seconds'] is! int ||
        capability['epoch'] is! String ||
        !_nonce.hasMatch(capability['epoch'] as String)) {
      throw const _RecoveryClipboardFailure('invalid_capability');
    }
    final mode = capability['expiry'];
    if (mode == 'unsupported' && capability['seconds'] == 0) {
      return const RecoveryClipboardWriteReceipt.unsupported();
    }
    final expected = _platform == TargetPlatform.windows
        ? 'nativeConditionalTimer'
        : 'systemItemExpiry';
    if (mode != expected || capability['seconds'] != 60) {
      throw const _RecoveryClipboardFailure('invalid_capability');
    }
    final epoch = capability['epoch'] as String;
    final Object? response;
    try {
      response = await _channel.invokeMethod<Object?>('writeRecovery', {
        'phrase': text,
        'epoch': epoch,
      });
    } catch (error) {
      // Channel errors after dispatch do not prove that the native write failed.
      _unknownWrite = true;
      throw _RecoveryClipboardFailure(
        'native_write_unknown',
        transport: _recoveryClipboardTransport(error),
      );
    }
    if (response is! Map ||
        response.length != 5 ||
        response['version'] is! int ||
        response['version'] != 1 ||
        response['seconds'] is! int ||
        response['epoch'] != epoch ||
        response['expiry'] != expected ||
        response['seconds'] != 60 ||
        response['copy'] is! String ||
        !_nonce.hasMatch(response['copy'] as String)) {
      _unknownWrite = true;
      throw const _RecoveryClipboardFailure('native_write_unknown');
    }
    return RecoveryClipboardWriteReceipt.owned(
      _NativeRecoveryClipboardOwnership(
        this,
        epoch,
        response['copy'] as String,
      ),
      _platform == TargetPlatform.windows
          ? RecoveryClipboardExpiryKind.nativeConditionalTimer
          : RecoveryClipboardExpiryKind.systemItemExpiry,
    );
  }

  @override
  Future<bool> compareAndClear(Object ownership) async {
    // Native-owned TTL is already attached to its item. A caller cannot clear
    // later clipboard contents or turn an opaque receipt into a global erase.
    throw const _RecoveryClipboardFailure('native_expiry_is_item_owned');
  }

  static final _nonce = RegExp(r'^[0-9a-f]{32}$');
}

final class _NativeRecoveryClipboardOwnership {
  const _NativeRecoveryClipboardOwnership(this.backend, this.epoch, this.copy);
  final RecoveryClipboardPlatformBackend backend;
  final String epoch;
  final String copy;
}

final class _RecoveryClipboardFailure implements Exception {
  const _RecoveryClipboardFailure(this.category, {this.transport});
  final String category;
  final String? transport;
  @override
  String toString() => transport == null
      ? 'RecoveryClipboardFailure($category)'
      : 'RecoveryClipboardFailure($category, $transport)';
}

// Native error messages may contain clipboard payloads. Only a fixed transport
// category reaches the caller's existing recovery_copy diagnostic.
String _recoveryClipboardTransport(Object error) =>
    error is PlatformException ? 'platform_channel' : 'unexpected_transport';

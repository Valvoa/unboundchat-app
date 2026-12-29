// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';

/// Production capture protection is currently supported only on native Android.
bool desktopViewerAvailableOn(TargetPlatform platform) =>
    !kIsWeb && platform == TargetPlatform.android;

enum DesktopViewerState {
  disconnected,
  connecting,
  watch,
  approving,
  control,
  releasing,
  locked,
  paused,
  unknown,
  failed,
}

/// Opaque, locally resolved help request. No desktop ticket or title is routed.
final class DesktopHelpTarget {
  const DesktopHelpTarget(this.binding, this.helpId);
  final String binding, helpId;
  @override
  bool operator ==(Object other) =>
      other is DesktopHelpTarget &&
      other.binding == binding &&
      other.helpId == helpId;
  @override
  int get hashCode => Object.hash(binding, helpId);
}

/// Presentation port. All live bytes and authority stay outside the widget.
abstract class DesktopViewer extends ChangeNotifier {
  DesktopViewerState get state;
  bool get biometricPromptActive => false;
  bool get canHandBack;
  Object get surfaceGeneration;
  Future<void> open();
  Future<void> takeOver({required bool confirmed});
  Future<void> handBack();
  void suspend({required bool locked});
  void close();
  Future<void> send(Uint8List bytes);
  Future<void> receive(Future<void> Function(Uint8List bytes) paint);
  void renderFailed(Object error);
}

/// The host must prove capture protection before any decrypted pixels appear.
abstract interface class DesktopCaptureGuard {
  Future<bool> protect();

  /// Keep native protection active until this owner's platform view has been
  /// physically removed/cleared. Never uncover a still-rendered retiring view.
  Future<void> release();
}

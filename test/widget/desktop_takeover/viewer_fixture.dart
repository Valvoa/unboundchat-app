// SPDX-License-Identifier: MIT
import 'dart:typed_data';
import 'package:unboundchat/features/desktop_takeover/domain/desktop_viewer.dart';

class Viewer extends DesktopViewer {
  DesktopViewerState current = DesktopViewerState.disconnected;
  int approvals = 0, releases = 0, closes = 0;
  Object generation = Object();
  @override
  DesktopViewerState get state => current;
  @override
  bool get canHandBack => current == DesktopViewerState.control;
  @override
  Object get surfaceGeneration => generation;
  void set(DesktopViewerState state) {
    current = state;
    generation = Object();
    notifyListeners();
  }

  @override
  Future<void> open() async => set(DesktopViewerState.watch);
  @override
  Future<void> takeOver({required bool confirmed}) async {
    if (confirmed) {
      approvals++;
      set(DesktopViewerState.control);
    }
  }

  @override
  Future<void> handBack() async {
    releases++;
    set(DesktopViewerState.disconnected);
  }

  @override
  void suspend({required bool locked}) =>
      set(locked ? DesktopViewerState.locked : DesktopViewerState.paused);
  @override
  void close() {
    closes++;
  }

  @override
  Future<void> send(Uint8List bytes) async {}
  @override
  Future<void> receive(Future<void> Function(Uint8List) paint) async {}
  @override
  void renderFailed(Object error) => set(DesktopViewerState.failed);
}

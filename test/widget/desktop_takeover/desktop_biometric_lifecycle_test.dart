// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/desktop_takeover/domain/desktop_viewer.dart';
import 'desktop_viewer_test.dart' show host, pumpFrames;
import 'viewer_fixture.dart';

class _BiometricViewer extends Viewer {
  bool nativePrompt = false;
  @override
  bool get biometricPromptActive => nativePrompt;
}

void main() {
  testWidgets(
    'native biometric focus does not cancel approval; background does',
    (tester) async {
      final viewer = _BiometricViewer();
      await host(tester, viewer);
      viewer.set(DesktopViewerState.approving);
      viewer.nativePrompt = true;
      await pumpFrames(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      expect(viewer.state, DesktopViewerState.approving);
      expect(find.byKey(const Key('pixels')), findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      expect(viewer.state, DesktopViewerState.paused);
      expect(viewer.releases, 0);
      viewer.nativePrompt = false;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      viewer.set(DesktopViewerState.approving);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      expect(viewer.state, DesktopViewerState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
    },
  );
}

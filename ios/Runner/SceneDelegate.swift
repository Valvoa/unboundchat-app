// SPDX-License-Identifier: MIT
import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  static let privacyChannelName = "com.marko.unboundchat/snapshot_privacy"
  private var privacy: ScenePrivacyCover?
  private var privacyChannel: FlutterMethodChannel?

  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    if let response = connectionOptions.notificationResponse,
       let app = UIApplication.shared.delegate as? AppDelegate {
      app.hermesApns.capture(response.notification.request.content.userInfo, tap: true) { _ in }
    }
    guard let windowScene = scene as? UIWindowScene else { return }
    privacy = ScenePrivacyCover(sceneIdentifier: session.persistentIdentifier) {
      UIWindow(windowScene: windowScene)
    }
    privacy?.deactivate() // Initial Flutter/settings readiness also fails covered.
  }

  override func sceneWillResignActive(_ scene: UIScene) {
    privacy?.deactivate()
    super.sceneWillResignActive(scene)
  }

  override func sceneDidEnterBackground(_ scene: UIScene) {
    privacy?.deactivate()
    super.sceneDidEnterBackground(scene)
  }

  override func sceneDidBecomeActive(_ scene: UIScene) {
    super.sceneDidBecomeActive(scene)
    (UIApplication.shared.delegate as? AppDelegate)?.hermesApns.refreshAuthorization()
    privacy?.activate()
    requestPrivacyFrame()
  }

  override func sceneDidDisconnect(_ scene: UIScene) {
    privacy?.deactivate()
    privacyChannel = nil
    super.sceneDidDisconnect(scene)
    privacy = nil
  }

  /// Called at activation and when Flutter installs its readiness handler.
  func requestPrivacyFrame() {
    guard let windowScene = window?.windowScene,
      windowScene.activationState == .foregroundActive,
      let controller = flutterController(window?.rootViewController),
      let challenge = privacy?.challenge
    else { return }
    let channel = FlutterMethodChannel(
      name: Self.privacyChannelName, binaryMessenger: controller.binaryMessenger
    )
    privacyChannel = channel
    channel.invokeMethod("frameReady", arguments: challenge) { [weak self, weak windowScene] response in
      DispatchQueue.main.async {
        guard let self, windowScene?.activationState == .foregroundActive else { return }
        self.privacy?.acknowledge(response)
      }
    }
  }

  private func flutterController(_ controller: UIViewController?) -> FlutterViewController? {
    if let flutter = controller as? FlutterViewController { return flutter }
    for child in controller?.children ?? [] {
      if let flutter = flutterController(child) { return flutter }
    }
    return nil
  }
}

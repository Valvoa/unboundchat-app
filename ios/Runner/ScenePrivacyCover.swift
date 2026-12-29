// SPDX-License-Identifier: MIT
import UIKit

/// One scene owns its opaque window and activation challenge. A Flutter frame
/// acknowledgement for another scene or an earlier activation cannot uncover it.
final class ScenePrivacyCover {
  private let sceneIdentifier: String
  private let makeWindow: () -> UIWindow
  private var cover: UIWindow?
  private var nonce = UUID().uuidString
  private var active = false

  init(sceneIdentifier: String, makeWindow: @escaping () -> UIWindow) {
    self.sceneIdentifier = sceneIdentifier
    self.makeWindow = makeWindow
  }

  var isCovered: Bool { cover != nil }

  func deactivate() {
    precondition(Thread.isMainThread)
    active = false
    nonce = UUID().uuidString
    show()
  }

  func activate() {
    precondition(Thread.isMainThread)
    active = true
    nonce = UUID().uuidString
    show()
  }

  var challenge: [String: String]? {
    active ? ["sceneId": sceneIdentifier, "nonce": nonce] : nil
  }

  @discardableResult
  func acknowledge(_ response: Any?) -> Bool {
    precondition(Thread.isMainThread)
    guard active, cover != nil,
      let value = response as? [String: String],
      value["sceneId"] == sceneIdentifier, value["nonce"] == nonce
    else { return false }
    cover?.isHidden = true
    cover = nil
    return true
  }

  private func show() {
    guard cover == nil else { return }
    let window = makeWindow()
    window.windowLevel = .alert + 1
    window.isOpaque = true
    window.backgroundColor = .black
    let controller = UIViewController()
    controller.view.backgroundColor = .black
    controller.view.isOpaque = true
    controller.view.accessibilityElementsHidden = true
    window.rootViewController = controller
    // Visibility does not make this the key window or redirect valid picker /
    // biometric interactions. Privacy remains independent of app-lock policy.
    window.isHidden = false
    cover = window
  }
}

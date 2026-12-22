// Copyright 2026 Rosnect contributors.
// SPDX-License-Identifier: Apache-2.0

import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  private let sensors = SensorBridge()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    if let controller = window?.rootViewController as? FlutterViewController {
      let messenger = controller.binaryMessenger
      sensors.register(with: messenger)
      FlutterMethodChannel(name: "rosnect/preferences", binaryMessenger: messenger)
        .setMethodCallHandler { call, result in
          let defaults = UserDefaults.standard
          switch call.method {
          case "getTheme":
            result(defaults.string(forKey: "theme") ?? "system")
          case "setTheme":
            guard let mode = call.arguments as? String, ["dark", "light"].contains(mode) else {
              result(FlutterError(code: "invalid_theme", message: "Expected dark or light", details: nil))
              return
            }
            defaults.set(mode, forKey: "theme")
            result(nil)
          default:
            result(FlutterMethodNotImplemented)
          }
        }
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}

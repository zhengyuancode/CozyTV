import CFNetwork
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let network = FlutterMethodChannel(
      name: "cozytv/network", binaryMessenger: engineBridge.applicationRegistrar.messenger())
    network.setMethodCallHandler { call, result in
      guard call.method == "proxySettings" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any],
            (settings[kCFNetworkProxiesHTTPEnable as String] as? NSNumber)?.boolValue == true,
            let host = settings[kCFNetworkProxiesHTTPProxy as String] as? String,
            let port = settings[kCFNetworkProxiesHTTPPort as String] as? Int,
            !host.isEmpty, (1...65535).contains(port) else {
        result(nil)
        return
      }
      let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
      let bypass = settings["ExceptionsList"] as? [String] ?? []
      result(["server": "\(address):\(port)", "bypass": bypass.joined(separator: ";")])
    }
    DriveAccess.register(engineBridge.applicationRegistrar.messenger())
  }
}

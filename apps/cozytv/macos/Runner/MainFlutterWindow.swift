import Cocoa
import FlutterMacOS
import SystemConfiguration

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    DriveAccess.register(flutterViewController.engine.binaryMessenger)
    let network = FlutterMethodChannel(
      name: "cozytv/network", binaryMessenger: flutterViewController.engine.binaryMessenger)
    network.setMethodCallHandler { call, result in
      guard call.method == "httpsProxy" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let settings = SCDynamicStoreCopyProxies(nil) as? [String: Any],
            (settings[kSCPropNetProxiesHTTPSEnable as String] as? NSNumber)?.boolValue == true,
            let host = settings[kSCPropNetProxiesHTTPSProxy as String] as? String,
            let port = settings[kSCPropNetProxiesHTTPSPort as String] as? Int,
            !host.isEmpty, (1...65535).contains(port) else {
        result(nil)
        return
      }
      result("PROXY \(host):\(port)")
    }

    super.awakeFromNib()
    if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
      title = "CozyTV · Build \(build)"
    }
  }
}

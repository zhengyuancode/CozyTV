import Cocoa
import FlutterMacOS
import Security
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
      guard call.method == "proxySettings" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let settings = SCDynamicStoreCopyProxies(nil) as? [String: Any] else {
        result(nil)
        return
      }
      func proxy(_ scheme: String, _ enabled: CFString, _ server: CFString, _ number: CFString) -> String? {
        guard (settings[enabled as String] as? NSNumber)?.boolValue == true,
              let host = settings[server as String] as? String,
              let port = settings[number as String] as? Int,
              !host.isEmpty, (1...65535).contains(port) else { return nil }
        let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)=\(address):\(port)"
      }
      let servers = [
        proxy("https", kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSProxy, kSCPropNetProxiesHTTPSPort),
        proxy("http", kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPProxy, kSCPropNetProxiesHTTPPort)
      ].compactMap { $0 }
      var bypass = settings[kSCPropNetProxiesExceptionsList as String] as? [String] ?? []
      if (settings[kSCPropNetProxiesExcludeSimpleHostnames as String] as? NSNumber)?.boolValue == true {
        bypass.append("<local>")
      }
      result(["server": servers.joined(separator: ";"), "bypass": bypass.joined(separator: ";")])
    }

    let localData = FlutterMethodChannel(
      name: "cozytv/local_data", binaryMessenger: flutterViewController.engine.binaryMessenger)
    localData.setMethodCallHandler { call, result in
      guard call.method == "listSecretKeys" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "flutter_secure_storage_service",
        kSecMatchLimit: kSecMatchLimitAll,
        kSecReturnAttributes: true,
      ]
      var items: AnyObject?
      let status = SecItemCopyMatching(query as CFDictionary, &items)
      if status == errSecItemNotFound {
        result([])
        return
      }
      guard status == errSecSuccess else {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "errSec \(status)"
        result(FlutterError(code: "keychain", message: message, details: status))
        return
      }
      let accounts = (items as? [[CFString: Any]] ?? []).compactMap {
        $0[kSecAttrAccount] as? String
      }
      result(accounts)
    }

    super.awakeFromNib()
    if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
      title = "CozyTV · Build \(build)"
    }
  }
}

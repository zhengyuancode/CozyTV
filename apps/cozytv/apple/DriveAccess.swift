import Foundation
import WebKit
#if os(macOS)
import Cocoa
import FlutterMacOS
#else
import UIKit
import Flutter
#endif

// Only the provider's interactive sign-in lives in WebKit. API sessions
// remain native, have no access to Safari, and never expose cookies to Dart.
final class DriveAccess: NSObject, WKNavigationDelegate, URLSessionTaskDelegate, @unchecked Sendable {
  private var sessions: [String: URLSession] = [:]
  private var login: FlutterResult?
  private var current = ""
  private var browser: WKWebView?
  #if os(macOS)
  private var sheet: NSWindow?
  #else
  private var sheet: UIViewController?
  #endif

  static func register(_ messenger: FlutterBinaryMessenger) {
    let access = DriveAccess()
    let channel = FlutterMethodChannel(name: "cozytv/drive", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, reply in
      access.handle(call, reply)
    }
  }

  private func handle(_ call: FlutterMethodCall, _ reply: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any],
          let provider = args["provider"] as? String, ["uc", "baidu"].contains(provider)
    else { reply(nil); return }
    let uc = provider == "uc"
    let domain = uc ? "uc.cn" : "baidu.com"
    let store = WKWebsiteDataStore.default()
    let key = provider + ":" + (args["handle"] as? String ?? "")
    switch call.method {
    case "login", "logout":
      guard login == nil else { reply(false); return }
      for id in Array(sessions.keys) where id.hasPrefix(provider + ":") {
        sessions.removeValue(forKey: id)?.invalidateAndCancel()
      }
      if call.method == "login" {
        present(provider, reply)
      } else {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: types) { records in
          let targets = records.filter { $0.displayName == domain || $0.displayName.hasSuffix("." + domain) }
          store.removeData(ofTypes: types, for: targets) { reply(true) }
        }
      }
    case "connect":
      guard login == nil else { reply(nil); return }
      store.httpCookieStore.getAllCookies { cookies in
        let scoped = cookies.filter {
          let host = $0.domain.lowercased()
          return (host == domain || host.hasSuffix("." + domain)) &&
            ($0.expiresDate ?? Date.distantFuture) > Date()
        }
        guard !scoped.isEmpty else { reply(nil); return }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 15
        for cookie in scoped { config.httpCookieStorage?.setCookie(cookie) }
        let id = UUID().uuidString
        self.sessions[provider + ":" + id] = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        reply(id)
      }
    case "close":
      sessions.removeValue(forKey: key)?.invalidateAndCancel()
      reply(true)
    case "request":
      guard let session = sessions[key], let op = args["op"] as? String,
            let query = args["query"] as? [String: String] else { reply(nil); return }
      let paths = uc ? [
        "account": "account/info", "member": "member", "create": "file", "list": "file/sort",
        "save": "share/sharepage/save", "task": "task", "delete": "file/delete",
        "original": "file/download", "play": "file/v2/play",
        "token": "share/sharepage/token", "detail": "share/sharepage/detail"
      ] : [
        "account": "api/gettemplatevariable", "create": "api/create", "list": "api/list",
        "save": "share/transfer", "original": "rest/2.0/xpan/multimedia",
        "delete": "api/filemanager", "verify": "share/verify"
      ]
      guard let path = paths[op] else { reply(nil); return }
      let origin = uc ? "https://drive.uc.cn" : "https://pan.baidu.com"
      let base = uc && op != "account" ? "https://pc-api.uc.cn/1/clouddrive" : origin
      var parts = URLComponents(string: base + "/" + path)!
      parts.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
      parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
      guard let url = parts.url else { reply(nil); return }
      var request = URLRequest(url: url)
      request.setValue(origin + "/", forHTTPHeaderField: "Referer")
      request.setValue(origin, forHTTPHeaderField: "Origin")
      request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
      if let body = args["body"] as? String {
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        request.setValue(uc ? "application/json" : "application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      }
      session.dataTask(with: request) { data, response, error in
        DispatchQueue.main.async {
          guard self.sessions[key] === session, error == nil, let data = data, data.count <= 1048576,
                let response = response as? HTTPURLResponse else { reply(nil); return }
          reply(["status": response.statusCode, "data": FlutterStandardTypedData(bytes: data)])
        }
      }.resume()
    default: reply(FlutterMethodNotImplemented)
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask,
                  willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                  completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
               decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    let hosts: Set<String> = current == "uc"
      ? ["drive.uc.cn","api.open.uc.cn","account.uc.cn","passport.uc.cn","open.weixin.qq.com"]
      : ["pan.baidu.com","passport.baidu.com","wappass.baidu.com","www.baidu.com","open.weixin.qq.com"]
    guard let url = action.request.url, url.scheme == "https", url.user == nil,
          url.port == nil || url.port == 443, hosts.contains(url.host ?? "") else {
      decisionHandler(.cancel); return
    }
    decisionHandler(.allow)
  }

  private func present(_ provider: String, _ reply: @escaping FlutterResult) {
    let uc = provider == "uc"
    let title = (uc ? "UC 网盘" : "百度网盘") + " · 仅用于登录"
    let config = WKWebViewConfiguration()
    config.mediaTypesRequiringUserActionForPlayback = .all
    let web = WKWebView(frame: .zero, configuration: config)
    web.navigationDelegate = self
    web.translatesAutoresizingMaskIntoConstraints = false
    #if os(macOS)
    guard let parent = NSApp.mainWindow ?? NSApp.keyWindow else { reply(false); return }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 650),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.title = title
    window.isReleasedWhenClosed = false
    let root = window.contentView!
    let cancel = NSButton(title: "取消", target: self, action: #selector(abortLogin))
    let done = NSButton(title: "已登录，返回 CozyTV", target: self, action: #selector(confirmLogin))
    let bar = NSStackView(views: [cancel, done])
    bar.spacing = 16
    root.addSubview(bar)
    root.addSubview(web)
    bar.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      bar.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
      bar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
      web.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 10),
      web.leadingAnchor.constraint(equalTo: root.leadingAnchor),web.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      web.bottomAnchor.constraint(equalTo: root.bottomAnchor)
    ])
    sheet = window
    parent.beginSheet(window)
    #else
    guard let parent = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
      .first(where: { $0.activationState == .foregroundActive })?.windows.first(where: { $0.isKeyWindow })?.rootViewController,
      parent.presentedViewController == nil else { reply(false); return }
    let page = UIViewController()
    page.view.backgroundColor = .systemBackground
    page.title = title
    page.navigationItem.leftBarButtonItem = UIBarButtonItem(title:"取消",style:.plain,target:self,action:#selector(abortLogin))
    page.navigationItem.rightBarButtonItem = UIBarButtonItem(title:"已登录",style:.done,target:self,action:#selector(confirmLogin))
    page.view.addSubview(web)
    NSLayoutConstraint.activate([
      web.topAnchor.constraint(equalTo: page.view.safeAreaLayoutGuide.topAnchor),
      web.leadingAnchor.constraint(equalTo: page.view.leadingAnchor),web.trailingAnchor.constraint(equalTo: page.view.trailingAnchor),
      web.bottomAnchor.constraint(equalTo: page.view.safeAreaLayoutGuide.bottomAnchor)
    ])
    let nav = UINavigationController(rootViewController: page)
    nav.modalPresentationStyle = .fullScreen
    nav.isModalInPresentation = true
    sheet = nav
    parent.present(nav, animated:true)
    #endif
    current = provider
    login = reply
    browser = web
    web.load(URLRequest(url: URL(string: uc ? "https://drive.uc.cn/" : "https://pan.baidu.com/disk/main")!))
  }
  @objc private func abortLogin() { finish(false) }
  @objc private func confirmLogin() { finish(true) }
  private func finish(_ ok: Bool) {
    browser?.stopLoading()
    browser?.navigationDelegate = nil
    browser = nil
    #if os(macOS)
    if let window = sheet { window.sheetParent?.endSheet(window) }
    #else
    sheet?.dismiss(animated:true)
    #endif
    sheet = nil
    let result = login
    login = nil
    result?(ok)
  }
}

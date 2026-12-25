import Cocoa
import AVKit
import FlutterMacOS
import SystemConfiguration

class MainFlutterWindow: NSWindow {
  private var airPlay: AirPlayWindow?
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    let cast = FlutterMethodChannel(name: "cozytv/airplay",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    cast.setMethodCallHandler { [weak self] call, result in
      guard let self, self.airPlay == nil, call.method == "present",
            let args = call.arguments as? [String: Any],
            let raw = args["url"] as? String, let url = URL(string: raw),
            ["http", "https"].contains(url.scheme ?? ""), url.user == nil else {
        result(FlutterError(code: "unavailable", message: "投屏不可用", details: nil))
        return
      }
      let start = (args["position"] as? NSNumber)?.int64Value ?? 0
      let window = AirPlayWindow(url: url, start: start) { [weak self] value in
        self?.airPlay = nil
        result(value)
      }
      self.airPlay = window
      window.showWindow(nil)
    }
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
  }
}

private final class AirPlayWindow: NSWindowController, NSWindowDelegate {
  private let player: AVPlayer
  private var finish: ((Any?) -> Void)?
  private let start: Int64

  init(url: URL, start: Int64, finish: @escaping (Any?) -> Void) {
    self.player = AVPlayer(url: url)
    self.finish = finish
    self.start = start
    let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    super.init(window: panel)
    panel.delegate = self
    panel.isReleasedWhenClosed = false
    panel.title = "CozyTV · AirPlay"
    panel.minSize = NSSize(width: 380, height: 260)
    panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
    panel.center()
    let video = AVPlayerView()
    video.player = player
    video.controlsStyle = .floating
    let picker = AVRoutePickerView()
    picker.player = player
    let label = NSTextField(labelWithString: "选择电视投屏，关闭窗口返回本机")
    let content = panel.contentView!
    for subview: NSView in [video, picker, label] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      content.addSubview(subview)
    }
    NSLayoutConstraint.activate([
      label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
      label.centerYAnchor.constraint(equalTo: picker.centerYAnchor),
      picker.topAnchor.constraint(equalTo: content.topAnchor, constant: 4),
      picker.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
      picker.widthAnchor.constraint(equalToConstant: 44),
      picker.heightAnchor.constraint(equalToConstant: 40),
      video.topAnchor.constraint(equalTo: picker.bottomAnchor, constant: 4),
      video.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      video.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      video.bottomAnchor.constraint(equalTo: content.bottomAnchor),
    ])
    player.allowsExternalPlayback = true
    if start > 0 { player.seek(to: CMTime(value: start, timescale: 1000)) }
    player.play()
  }

  required init?(coder: NSCoder) { nil }

  func windowWillClose(_ notification: Notification) {
    player.pause()
    let seconds = player.currentTime().seconds
    let failed = player.currentItem?.status == .failed
    player.replaceCurrentItem(with: nil)
    let callback = finish
    finish = nil
    if failed {
      callback?(FlutterError(code: "media", message: "此线路不支持 AirPlay", details: nil))
    } else {
      callback?(seconds.isFinite ? Int64(seconds * 1000) : start)
    }
  }
}

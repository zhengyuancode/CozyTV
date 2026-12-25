import AVFAudio
import AVKit
import Flutter
import MediaPlayer
import UIKit

// The panel uses the system view directly so hardware buttons and audio
// route changes are reflected even if a route disallows gesture control.
private final class VolumeControl: NSObject, FlutterPlatformView {
  private let control: MPVolumeView

  init(frame: CGRect) {
    control = MPVolumeView(frame: frame)
    super.init()
  }

  func view() -> UIView { control }
}

private final class VolumeControlFactory: NSObject, FlutterPlatformViewFactory {
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?)
    -> FlutterPlatformView {
    VolumeControl(frame: frame)
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var volumeView: MPVolumeView?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let cast = FlutterMethodChannel(name: "cozytv/airplay",
      binaryMessenger: engineBridge.applicationRegistrar.messenger())
    cast.setMethodCallHandler { call, result in
      guard call.method == "present", let args = call.arguments as? [String: Any],
            let raw = args["url"] as? String, let url = URL(string: raw),
            ["http", "https"].contains(url.scheme ?? ""), url.user == nil,
            let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
            var presenter = scene.keyWindow?.rootViewController else {
        result(FlutterError(code: "unavailable", message: "投屏不可用", details: nil))
        return
      }
      while let next = presenter.presentedViewController { presenter = next }
      let screen = AirPlayScreen()
      screen.modalPresentationStyle = .fullScreen
      screen.result = result
      screen.start = (args["position"] as? NSNumber)?.int64Value ?? 0
      screen.video.player = AVPlayer(url: url)
      presenter.present(screen, animated: true)
    }
    engineBridge.pluginRegistry.registrar(forPlugin: "CozyVolumeControl")?.register(
      VolumeControlFactory(), withId: "cozytv/volume_control")
    let channel = FlutterMethodChannel(
      name: "cozytv/playback_levels",
      binaryMessenger: engineBridge.applicationRegistrar.messenger())
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(FlutterMethodNotImplemented); return }
      self.handleLevels(call, result)
    }
  }

  // AVAudioSession.outputVolume is read-only. Keep a system volume control
  // attached to the playing scene only for the lifetime of the video page.
  private func handleLevels(_ call: FlutterMethodCall, _ result: FlutterResult) {
    if call.method == "release" {
      volumeView?.removeFromSuperview()
      volumeView = nil
      result(nil)
      return
    }
    guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
      .first(where: { $0.activationState == .foregroundActive }),
      let window = scene.keyWindow else {
      result(FlutterError(code: "inactive", message: "播放器窗口不可用", details: nil))
      return
    }
    if call.method == "read" {
      if volumeView?.window !== window {
        volumeView?.removeFromSuperview()
        let view = MPVolumeView(frame: CGRect(x: -400, y: 0, width: 280, height: 44))
        view.accessibilityElementsHidden = true
        window.addSubview(view)
        view.layoutIfNeeded()
        volumeView = view
      }
      result(["brightness": Double(scene.screen.brightness),
              "volume": Double(AVAudioSession.sharedInstance().outputVolume)])
      return
    }
    guard let requested = call.arguments as? Double, requested.isFinite else {
      result(FlutterMethodNotImplemented)
      return
    }
    let level = min(1, max(0, requested))
    switch call.method {
    case "brightness":
      scene.screen.brightness = CGFloat(level)
    case "volume":
      guard let slider = volumeView?.subviews.compactMap({ $0 as? UISlider }).first,
            slider.isEnabled else {
        result(FlutterError(code: "unavailable", message: "请用设备音量键调整", details: nil))
        return
      }
      slider.setValue(Float(level), animated: false)
      slider.sendActions(for: .valueChanged)
      slider.sendActions(for: .touchUpInside)
    default:
      result(FlutterMethodNotImplemented)
      return
    }
    result(nil)
  }
}

// media_kit renders an mpv texture. AirPlay video needs an AVPlayer asset,
// not just a change of the system audio route.
private final class AirPlayScreen: UIViewController {
  let video = AVPlayerViewController()
  var result: FlutterResult?
  var start: Int64 = 0

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black
    video.allowsPictureInPicturePlayback = false
    video.player?.allowsExternalPlayback = true
    let done = UIButton(type: .system)
    done.setTitle("返回本机", for: .normal)
    done.addTarget(self, action: #selector(finish), for: .touchUpInside)
    let title = UILabel()
    title.text = "AirPlay · 选择电视"
    title.textColor = .white
    title.font = .systemFont(ofSize: 15)
    let picker = AVRoutePickerView()
    picker.prioritizesVideoDevices = true
    picker.tintColor = .white
    picker.activeTintColor = .systemGreen
    addChild(video)
    for subview: UIView in [done, title, picker, video.view!] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(subview)
    }
    video.didMove(toParent: self)
    let guide = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      done.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 14),
      done.topAnchor.constraint(equalTo: guide.topAnchor),
      done.heightAnchor.constraint(equalToConstant: 48),
      picker.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -12),
      picker.centerYAnchor.constraint(equalTo: done.centerYAnchor),
      picker.widthAnchor.constraint(equalToConstant: 48),
      picker.heightAnchor.constraint(equalToConstant: 48),
      title.centerYAnchor.constraint(equalTo: done.centerYAnchor),
      title.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
      video.view.topAnchor.constraint(equalTo: done.bottomAnchor),
      video.view.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
      video.view.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
      video.view.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
    ])
    if let player = video.player {
      if start > 0 { player.seek(to: CMTime(value: start, timescale: 1000)) }
      player.play()
    }
  }

  @objc private func finish() {
    guard let result else { return }
    self.result = nil
    let player = video.player
    let seconds = player?.currentTime().seconds ?? .nan
    let failed = player?.currentItem?.status == .failed
    player?.pause()
    video.player = nil
    player?.replaceCurrentItem(with: nil)
    dismiss(animated: true) {
      if failed {
        result(FlutterError(code: "media", message: "此线路不支持 AirPlay", details: nil))
      } else {
        result(seconds.isFinite ? Int64(seconds * 1000) : self.start)
      }
    }
  }
}

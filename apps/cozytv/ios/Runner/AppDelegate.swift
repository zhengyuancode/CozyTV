import AVFAudio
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

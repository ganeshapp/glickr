import AVFoundation
import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController
    self.setContentSize(NSSize(width: 1100, height: 760))
    self.contentMinSize = NSSize(width: 400, height: 600)
    self.center()
    self.delegate = self

    RegisterGeneratedPlugins(registry: flutterViewController)

    let video = FlutterMethodChannel(
      name: "glickr/video", binaryMessenger: flutterViewController.engine.binaryMessenger)
    video.setMethodCallHandler { call, result in
      guard call.method == "poster", let path = call.arguments as? String else {
        result(FlutterMethodNotImplemented)
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        let data = videoPoster(path)
        DispatchQueue.main.async { result(data.map { FlutterStandardTypedData(bytes: $0) }) }
      }
    }

    super.awakeFromNib()
  }

  // Closing the only window quits (AppDelegate), so route it through Quit:
  // that goes through applicationShouldTerminate, where the Dart side
  // (AppLifecycleListener.onExitRequested) can refuse while an upload runs.
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    NSApp.terminate(nil)
    return false
  }
}

// Bound the pixel count before decoding a frame from a large phone video.
// Always reply, even for a damaged file, so the next tile can start decoding.
private func videoPoster(_ path: String) -> Data? {
  let asset = AVURLAsset(url: URL(fileURLWithPath: path))
  let generator = AVAssetImageGenerator(asset: asset)
  generator.appliesPreferredTrackTransform = true
  generator.maximumSize = CGSize(width: 240, height: 240)
  guard let frame = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
  return NSBitmapImageRep(cgImage: frame).representation(
    using: .jpeg, properties: [.compressionFactor: 0.8])
}

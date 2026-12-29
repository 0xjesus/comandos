import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController
    self.title = "ComandOS"
    self.appearance = NSAppearance(named: .darkAqua)
    self.backgroundColor = NSColor(srgbRed: 10/255.0, green: 13/255.0, blue: 19/255.0, alpha: 1.0)
    self.minSize = NSSize(width: 900, height: 600)
    self.setContentSize(NSSize(width: 1440, height: 900))
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)
    MacNotifyLoopbackServer.shared.start()

    let channel = FlutterMethodChannel(
      name: "comandos/native",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "activateWindow":
        DispatchQueue.main.async {
          NSApp.activate(ignoringOtherApps: true)
          self?.makeKeyAndOrderFront(nil)
          result(true)
        }
      case "openUrl":
        if let args = call.arguments as? [String: Any],
           let raw = args["url"] as? String,
           let url = URL(string: raw) {
          result(NSWorkspace.shared.open(url))
        } else {
          result(false)
        }
      case "openSettings":
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
          result(NSWorkspace.shared.open(url))
        } else {
          result(false)
        }
      default:
        result(nil)
      }
    }

    super.awakeFromNib()
  }
}

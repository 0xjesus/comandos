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

    super.awakeFromNib()
  }
}

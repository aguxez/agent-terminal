import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    // Open in the roomy three-region desk (>= 1280 x 600), while still allowing
    // resize down through tablet and phone bands.
    let visible = self.screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let size = NSSize(
      width: min(1280, visible.width),
      height: min(820, visible.height)
    )
    let origin = NSPoint(
      x: visible.midX - size.width / 2,
      y: visible.midY - size.height / 2
    )
    self.contentViewController = flutterViewController
    self.setFrame(NSRect(origin: origin, size: size), display: true)
    self.minSize = NSSize(width: 360, height: 600)
    // A restored frame from the phone-sized builds would undo the desk size.
    self.isRestorable = false

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }
}

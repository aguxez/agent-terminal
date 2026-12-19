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

    let clipboardChannel = FlutterMethodChannel(
      name: "redil/clipboard",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    clipboardChannel.setMethodCallHandler { call, result in
      guard call.method == "readImage" else {
        result(FlutterMethodNotImplemented)
        return
      }
      result(Self.readClipboardImage())
    }

    super.awakeFromNib()
  }

  private static let imageExtensions: [String: String] = [
    "png": "image/png",
    "jpg": "image/jpeg",
    "jpeg": "image/jpeg",
    "gif": "image/gif",
    "webp": "image/webp",
    "heic": "image/heic",
  ]

  private static let directImageTypes: [(NSPasteboard.PasteboardType, String)] = [
    (NSPasteboard.PasteboardType("public.png"), "image/png"),
    (NSPasteboard.PasteboardType("public.jpeg"), "image/jpeg"),
    (NSPasteboard.PasteboardType("com.compuserve.gif"), "image/gif"),
    (NSPasteboard.PasteboardType("org.webmproject.webp"), "image/webp"),
    (NSPasteboard.PasteboardType("public.heic"), "image/heic"),
  ]

  private static func readClipboardImage() -> [String: Any]? {
    let pasteboard = NSPasteboard.general
    if let urls = pasteboard.readObjects(
      forClasses: [NSURL.self],
      options: [.urlReadingFileURLsOnly: true]
    ) as? [URL], let url = urls.first {
      // A non-image file URL carries Finder's TIFF icon on the pasteboard;
      // stop here instead of attaching the icon.
      guard let mime = imageExtensions[url.pathExtension.lowercased()],
            let data = try? Data(contentsOf: url),
            !data.isEmpty else {
        return nil
      }
      return ["mimeType": mime, "bytes": FlutterStandardTypedData(bytes: data)]
    }
    for (type, mime) in directImageTypes {
      if let data = pasteboard.data(forType: type), !data.isEmpty {
        return ["mimeType": mime, "bytes": FlutterStandardTypedData(bytes: data)]
      }
    }
    if let tiff = pasteboard.data(forType: .tiff),
       let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]),
       !png.isEmpty {
      return ["mimeType": "image/png", "bytes": FlutterStandardTypedData(bytes: png)]
    }
    return nil
  }
}

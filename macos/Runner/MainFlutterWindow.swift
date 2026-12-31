import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var scopes: [String: [URL]] = [:]

  private func folderAccess(_ call: FlutterMethodCall, _ result: FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    if call.method == "release", let path = args["path"] as? String {
      scopes[path]?.popLast()?.stopAccessingSecurityScopedResource()
      if scopes[path]?.isEmpty == true { scopes.removeValue(forKey: path) }
      result(nil)
      return
    }
    guard call.method == "access", let token = args["token"] as? String,
          let data = Data(base64Encoded: token) else { result(FlutterMethodNotImplemented); return }
    do {
      var stale = false
      let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
      let url = try URL(resolvingBookmarkData: data, options: options,
                        relativeTo: nil, bookmarkDataIsStale: &stale)
      guard url.startAccessingSecurityScopedResource() else {
        result(FlutterError(code: "permission", message: "目录授权已失效，请重新选择目录。", details: nil))
        return
      }
      scopes[url.path, default: []].append(url)
      result(url.path)
    } catch {
      result(FlutterError(code: "permission", message: error.localizedDescription, details: nil))
    }
  }
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    FlutterMethodChannel(name: "nas/transfer-folders", binaryMessenger: flutterViewController.engine.binaryMessenger)
      .setMethodCallHandler { [weak self] call, result in
        guard let self = self else { result(nil); return }
        guard call.method == "pick" else { self.folderAccess(call, result); return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.beginSheetModal(for: self) { response in
          guard response == .OK, let url = panel.url else { result(nil); return }
          do {
            let data = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            result(["token": data.base64EncodedString(), "label": url.path])
          } catch { result(FlutterError(code: "bookmark", message: error.localizedDescription, details: nil)) }
        }
      }

    super.awakeFromNib()
  }
}

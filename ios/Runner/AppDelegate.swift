import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, UIDocumentPickerDelegate {
  private var folderResult: FlutterResult?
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
      let options: URL.BookmarkResolutionOptions = []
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

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    folderResult?(nil)
    folderResult = nil
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    defer { folderResult = nil }
    guard let url = urls.first, url.startAccessingSecurityScopedResource() else {
      folderResult?(FlutterError(code: "permission", message: "无法访问此目录。", details: nil)); return
    }
    defer { url.stopAccessingSecurityScopedResource() }
    do {
      let data = try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
      folderResult?(["token": data.base64EncodedString(), "label": url.path])
    } catch { folderResult?(FlutterError(code: "bookmark", message: error.localizedDescription, details: nil)) }
  }
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    if let host = window?.rootViewController as? FlutterViewController {
      FlutterMethodChannel(name: "nas/transfer-folders", binaryMessenger: host.binaryMessenger)
        .setMethodCallHandler { [weak self, weak host] call, result in
          guard let self = self, let host = host else { result(nil); return }
          guard call.method == "pick" else { self.folderAccess(call, result); return }
          guard self.folderResult == nil else { result(nil); return }
          self.folderResult = result
          let picker = UIDocumentPickerViewController(documentTypes: ["public.folder"], in: .open)
          picker.delegate = self
          host.present(picker, animated: true)
        }
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}

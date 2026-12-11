import Flutter
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, UIDocumentPickerDelegate {
  private var pendingBackup: (result: FlutterResult, destination: URL?)?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    excludeDownloadsFromBackup()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let channel = FlutterMethodChannel(
      name: "bilibeats/backup", binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    channel.setMethodCallHandler { [weak self] call, result in
      self?.pickBackup(call, result: result)
    }
  }

  private func pickBackup(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "open" || call.method == "save" else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard pendingBackup == nil,
          let args = call.arguments as? [String: Any], let path = args["path"] as? String,
          var presenter = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow })?.rootViewController else {
      result(FlutterError(code: "picker", message: "File picker unavailable", details: nil))
      return
    }
    while let next = presenter.presentedViewController { presenter = next }
    let file = URL(fileURLWithPath: path)
    let saving = call.method == "save"
    let picker = saving
      ? UIDocumentPickerViewController(forExporting: [file], asCopy: true)
      : UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
    pendingBackup = (result, saving ? nil : file)
    picker.delegate = self
    picker.allowsMultipleSelection = false
    presenter.present(picker, animated: true)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let operation = pendingBackup
    pendingBackup = nil
    operation?.result(false)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let operation = pendingBackup else { return }
    pendingBackup = nil
    guard let source = urls.first else { operation.result(false); return }
    guard let destination = operation.destination else { operation.result(true); return }
    DispatchQueue.global(qos: .userInitiated).async {
      let scoped = source.startAccessingSecurityScopedResource()
      defer { if scoped { source.stopAccessingSecurityScopedResource() } }
      do {
        try FileManager.default.moveItem(at: source, to: destination)
        DispatchQueue.main.async { operation.result(true) }
      } catch {
        DispatchQueue.main.async {
          operation.result(FlutterError(code: "backup_io", message: "Cannot read backup", details: nil))
        }
      }
    }
  }

  /// Downloaded audio and cached covers can be fetched again; they do not
  /// belong in an iCloud or computer backup (Android excludes all app data).
  /// Nor does the Bilibili login (bilibeat_private) or unpacked model weights
  /// (song_model).
  private func excludeDownloadsFromBackup() {
    let files = FileManager.default
    let folders: [(FileManager.SearchPathDirectory, String)] = [
      (.documentDirectory, "bilibeat_audio"),
      (.applicationSupportDirectory, "bilibeat_covers"),
      (.documentDirectory, "bilibeat_private"),
      (.applicationSupportDirectory, "song_model"),
    ]
    for (base, name) in folders {
      guard let root = files.urls(for: base, in: .userDomainMask).first else { continue }
      var folder = root.appendingPathComponent(name, isDirectory: true)
      try? files.createDirectory(at: folder, withIntermediateDirectories: true)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try? folder.setResourceValues(values)
    }
  }
}

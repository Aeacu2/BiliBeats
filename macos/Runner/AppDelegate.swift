import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  private var filesChannel: FlutterMethodChannel?
  private var backupChannel: FlutterMethodChannel?

  override func applicationDidFinishLaunching(_ notification: Notification) {
    if FlutterAppDelegate.instancesRespond(
      to: #selector(NSApplicationDelegate.applicationDidFinishLaunching(_:))) {
      super.applicationDidFinishLaunching(notification)
    }
    excludeFromBackup()
    registerFilesChannel()
    registerBackupChannel()
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  private func registerFilesChannel() {
    guard let controller = mainFlutterWindow?.contentViewController as? FlutterViewController else {
      return
    }
    let channel = FlutterMethodChannel(
      name: "bilibeats/files",
      binaryMessenger: controller.engine.binaryMessenger
    )
    channel.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any]
      let path = args?["path"] as? String
      switch call.method {
      case "openAudioFile":
        guard let path = path, !path.isEmpty else {
          result(false)
          return
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
          result(false)
          return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        result(true)
      case "openAudioFolder":
        guard let path = path, !path.isEmpty else {
          result(false)
          return
        }
        let files = FileManager.default
        var isDir: ObjCBool = false
        if !files.fileExists(atPath: path, isDirectory: &isDir) {
          do {
            try files.createDirectory(atPath: path, withIntermediateDirectories: true)
          } catch {
            result(false)
            return
          }
        } else if !isDir.boolValue {
          result(false)
          return
        }
        result(NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true)))
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    filesChannel = channel
  }

  private func registerBackupChannel() {
    guard let controller = mainFlutterWindow?.contentViewController as? FlutterViewController else {
      return
    }
    let channel = FlutterMethodChannel(
      name: "bilibeats/backup", binaryMessenger: controller.engine.binaryMessenger
    )
    channel.setMethodCallHandler { call, result in
      guard call.method == "open" || call.method == "save" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let args = call.arguments as? [String: Any], let path = args["path"] as? String else {
        result(FlutterError(code: "path", message: "Missing backup path", details: nil))
        return
      }
      let file = URL(fileURLWithPath: path)
      let saving = call.method == "save"
      let panel: NSSavePanel
      if saving {
        panel = NSSavePanel()
        panel.nameFieldStringValue = file.lastPathComponent
      } else {
        let open = NSOpenPanel()
        open.canChooseDirectories = false
        open.allowsMultipleSelection = false
        panel = open
      }
      panel.begin { response in
        guard response == .OK, let selected = panel.url else { result(false); return }
        DispatchQueue.global(qos: .userInitiated).async {
          let files = FileManager.default
          do {
            if saving {
              _ = try files.replaceItemAtIfPresent(selected, with: file)
            } else {
              try files.copyItem(at: selected, to: file)
            }
            DispatchQueue.main.async { result(true) }
          } catch {
            DispatchQueue.main.async {
              result(FlutterError(code: "backup_io", message: "Cannot copy backup file", details: nil))
            }
          }
        }
      }
    }
    backupChannel = channel
  }

  /// Downloaded audio, cached covers, login credentials, and unpacked model
  /// weights do not belong in Time Machine backups.
  private func excludeFromBackup() {
    let files = FileManager.default
    var folders: [URL] = []
    if let docs = files.urls(for: .documentDirectory, in: .userDomainMask).first {
      folders.append(docs.appendingPathComponent("bilibeat_audio", isDirectory: true))
      folders.append(docs.appendingPathComponent("bilibeat_private", isDirectory: true))
    }
    if let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
       let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty {
      let appSupport = support.appendingPathComponent(bundleId, isDirectory: true)
      folders.append(appSupport.appendingPathComponent("bilibeat_covers", isDirectory: true))
      folders.append(appSupport.appendingPathComponent("song_model", isDirectory: true))
    }
    for var folder in folders {
      try? files.createDirectory(at: folder, withIntermediateDirectories: true)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try? folder.setResourceValues(values)
    }
  }
}

private extension FileManager {
  /// The source is already a complete archive. Keep an existing backup
  /// intact until the replacement succeeds.
  func replaceItemAtIfPresent(_ destination: URL, with source: URL) throws -> URL? {
    if !fileExists(atPath: destination.path) {
      try copyItem(at: source, to: destination)
      return destination
    }
    let replacement = try url(
      for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true
    )
    defer { try? removeItem(at: replacement) }
    let temp = replacement.appendingPathComponent(source.lastPathComponent)
    try copyItem(at: source, to: temp)
    return try replaceItemAt(destination, withItemAt: temp)
  }
}

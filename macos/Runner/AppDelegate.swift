import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  private var filesChannel: FlutterMethodChannel?

  override func applicationDidFinishLaunching(_ notification: Notification) {
    if FlutterAppDelegate.instancesRespond(
      to: #selector(NSApplicationDelegate.applicationDidFinishLaunching(_:))) {
      super.applicationDidFinishLaunching(notification)
    }
    excludeFromBackup()
    registerFilesChannel()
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

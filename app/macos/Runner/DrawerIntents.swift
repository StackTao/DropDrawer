import AppIntents
import Foundation

// Shortcuts actions (and Spotlight / Siri phrases on macOS 13+). Every action
// opens DropDrawer and hands its input to Dart the same way the Services menu
// does (`onOpenFiles` / `onOpenText`, AGENTS 4o), so signing in first and the
// rest work as usual. Titles are localized in Localizable.xcstrings, phrases
// in AppShortcuts.xcstrings.

@available(macOS 13, *)
enum DrawerIntentError: Error, CustomLocalizedStringResourceConvertible {
  case notReady
  case unreadableFile

  var localizedStringResource: LocalizedStringResource {
    switch self {
    case .notReady: return "DropDrawer isn't ready yet. Try again in a moment."
    case .unreadableFile: return "One of the files couldn't be read."
    }
  }
}

@MainActor
@available(macOS 13, *)
private func drawerWindow() throws -> MainFlutterWindow {
  guard let window = MainFlutterWindow.sharedInstance else { throw DrawerIntentError.notReady }
  return window
}

@available(macOS 13, *)
struct AddFilesToDrawerIntent: AppIntent {
  static let title: LocalizedStringResource = "Add Files to DropDrawer"
  static let description = IntentDescription(
    "Puts files into the drawer for your other devices."
  )
  static let openAppWhenRun = true

  @Parameter(title: "Files", supportedTypeIdentifiers: ["public.item"])
  var files: [IntentFile]

  @MainActor
  func perform() async throws -> some IntentResult {
    let window = try drawerWindow()
    var paths: [String] = []
    for file in files {
      guard let path = ShortcutFiles.path(for: file) else { throw DrawerIntentError.unreadableFile }
      paths.append(path)
    }
    window.openFiles(paths)
    return .result()
  }
}

@available(macOS 13, *)
struct SendTextToDrawerIntent: AppIntent {
  static let title: LocalizedStringResource = "Send Text to DropDrawer"
  static let description = IntentDescription(
    "Puts text into the drawer for your other devices."
  )
  static let openAppWhenRun = true

  @Parameter(title: "Text", inputOptions: String.IntentInputOptions(multiline: true))
  var text: String

  @MainActor
  func perform() async throws -> some IntentResult {
    try drawerWindow().openText(text)
    return .result()
  }
}

@available(macOS 13, *)
struct OpenDrawerIntent: AppIntent {
  static let title: LocalizedStringResource = "Open DropDrawer"
  static let description = IntentDescription("Opens the drawer.")
  static let openAppWhenRun = true

  @MainActor
  func perform() async throws -> some IntentResult {
    try drawerWindow().revealDrawer()
    return .result()
  }
}

@available(macOS 13, *)
struct DropDrawerShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(intent: OpenDrawerIntent(), phrases: ["Open \(.applicationName)"])
    AppShortcut(intent: AddFilesToDrawerIntent(), phrases: ["Add files to \(.applicationName)"])
    AppShortcut(intent: SendTextToDrawerIntent(), phrases: ["Send text to \(.applicationName)"])
  }
}

/// Where a file from Shortcuts can stay while it's in the drawer: a file of
/// the user's as it is; one Shortcuts made for this run (its temporary
/// folder, or no file at all) is copied into DropDrawer's own folder first,
/// because Shortcuts deletes those when the action ends.
@available(macOS 13, *)
enum ShortcutFiles {
  static func path(for file: IntentFile) -> String? {
    if let url = file.fileURL, url.isFileURL, !isTemporary(url) {
      let scoped = url.startAccessingSecurityScopedResource()
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      if FileManager.default.fileExists(atPath: url.path) { return url.path }
    }
    return copy(file)
  }

  static func isTemporary(_ url: URL) -> Bool {
    let path = url.resolvingSymlinksInPath().path
    let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
    return path.hasPrefix(temporary + "/") || path.hasPrefix("/private/var/folders/")
      || path.hasPrefix("/private/tmp/") || path.contains("/group.com.apple.shortcuts/")
  }

  private static func copy(_ file: IntentFile) -> String? {
    guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    else { return nil }
    let name = safeName(file.filename)
    let folder = base
      .appendingPathComponent(Bundle.main.bundleIdentifier ?? "DropDrawer", isDirectory: true)
      .appendingPathComponent("Shortcuts", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let target = folder.appendingPathComponent(name)
      if let source = file.fileURL, FileManager.default.fileExists(atPath: source.path) {
        try FileManager.default.copyItem(at: source, to: target)
      } else {
        try file.data.write(to: target, options: .atomic)
      }
      return target.path
    } catch {
      return nil
    }
  }

  /// A plain file name: no folders, nothing hidden, never empty.
  static func safeName(_ name: String) -> String {
    let last = (name as NSString).lastPathComponent
      .replacingOccurrences(of: ":", with: "_")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmed = String(last.drop(while: { $0 == "." }))
    return trimmed.isEmpty ? "Shortcut file" : trimmed
  }
}

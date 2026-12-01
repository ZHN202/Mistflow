import AppKit
import ColorSync
import UniformTypeIdentifiers

enum SystemWallpaperSelection: Hashable {
    case aerial(String)
    case movie(URL)
    case system
}

struct DesktopWallpaperRecord: Equatable {
    let selection: SystemWallpaperSelection
    let provider: String
    let configuration: [String: Any]
    let options: Any?
    private let identity: NSDictionary

    static var system: Self { Self() }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selection == rhs.selection && lhs.identity.isEqual(rhs.identity)
    }

    init?(profile: [String: Any]) {
        let variant = (profile["Desktop"] as? [String: Any]) ?? (profile["Linked"] as? [String: Any])
        guard let content = variant?["Content"] as? [String: Any],
              let entries = content["Choices"] as? [[String: Any]],
              let first = entries.first, let provider = first["Provider"] as? String else { return nil }
        var normalized = [[String: Any]]()
        for entry in entries {
            var choice = [String: Any]()
            choice["Provider"] = entry["Provider"]
            if let raw = entry["Configuration"] as? Data {
                choice["Configuration"] = (try? PropertyListSerialization.propertyList(from: raw, format: nil)) ?? raw
            } else {
                choice["Configuration"] = entry["Configuration"]
            }
            choice["Files"] = entry["Files"] ?? []
            normalized.append(choice)
        }
        self.provider = provider
        self.configuration = normalized[0]["Configuration"] as? [String: Any] ?? [:]
        if let encoded = content["EncodedOptionValues"] as? Data {
            self.options = (try? PropertyListSerialization.propertyList(from: encoded, format: nil)) ?? encoded
        } else {
            self.options = content["EncodedOptionValues"]
        }
        self.identity = ["choices": normalized, "options": options ?? ""]
        // For a slideshow, the first choice is not necessarily the displayed wallpaper.
        guard entries.count == 1 else { selection = .system; return }
        if provider.lowercased().contains("aerial"),
           let identifier = configuration["assetID"] as? String, let uuid = UUID(uuidString: identifier) {
            selection = .aerial(uuid.uuidString)
        } else if let movie = Self.directMovie(files: first["Files"], configuration: configuration) {
            selection = .movie(movie)
        } else {
            selection = .system
        }
    }

    private init() {
        selection = .system
        provider = ""
        configuration = [:]
        options = nil
        identity = [:]
    }

    private static func directMovie(files: Any?, configuration: [String: Any]) -> URL? {
        // Use only an explicit local file URL/path, never unrelated strings or
        // Photos library identifiers from a provider configuration.
        var candidates: [Any] = []
        if let list = files as? [Any], list.count == 1 { candidates += list }
        for key in ["fileURL", "videoURL", "URL", "url", "path"] {
            if let value = configuration[key] { candidates.append(value) }
        }
        for candidate in candidates {
            let fields = candidate as? [String: Any]
            let string = (candidate as? String) ?? ["relative", "URL", "url", "path", "RelativePath"].compactMap { fields?[$0] as? String }.first
            guard let string else { continue }
            let url = string.hasPrefix("/") ? URL(fileURLWithPath: string) : URL(string: string)
            guard let url, url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" else { continue }
            let ext = url.pathExtension.lowercased()
            guard ["mov", "mp4", "m4v"].contains(ext) ||
                    UTType(filenameExtension: ext)?.conforms(to: .movie) == true else { continue }
            return url.standardizedFileURL
        }
        return nil
    }
}

struct SystemWallpaperStore {
    private let root: [String: Any]
    let hasSpaces: Bool

    private static func containsDesktop(_ node: [String: Any]) -> Bool {
        if node["Desktop"] != nil || node["Linked"] != nil {
            if DesktopWallpaperRecord(profile: node) != nil { return true }
        }
        for (key, value) in node where !["Idle", "Desktop", "Linked"].contains(key) {
            if let child = value as? [String: Any], containsDesktop(child) { return true }
        }
        return false
    }

    init?(data: Data) {
        guard let root = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              Self.containsDesktop(root) else { return nil }
        self.root = root
        let displays = root["Displays"] as? [String: [String: Any]] ?? [:]
        hasSpaces = !(root["Spaces"] as? [String: Any] ?? [:]).isEmpty ||
            displays.values.contains { !(($0["Spaces"] as? [String: Any]) ?? [:]).isEmpty }
    }

    func record(displayKeys: [String], spaceKeys: [String]) -> DesktopWallpaperRecord? {
        typealias Dict = [String: Any]
        func match(_ map: Any?, _ keys: [String]) -> Dict? {
            guard let map = map as? Dict else { return nil }
            for key in keys {
                if let value = map[key] as? Dict { return value }
                if let pair = map.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame }),
                   let value = pair.value as? Dict { return value }
            }
            return nil
        }
        let display = match(root["Displays"], displayKeys)
        let space = match(root["Spaces"], spaceKeys)
        let candidates: [Dict?] = [
            match(space?["Displays"], displayKeys), match(display?["Spaces"], spaceKeys),
            match(space, displayKeys), space?["Default"] as? Dict, space,
            display, root["AllSpacesAndDisplays"] as? Dict, root["SystemDefault"] as? Dict
        ]
        for case let candidate? in candidates {
            if let record = DesktopWallpaperRecord(profile: candidate) { return record }
        }
        return nil
    }

    static func spaceIDs(monitors: [[String: Any]], displayKeys: [String]) -> [String] {
        for displayKey in displayKeys {
            for monitor in monitors {
                guard let id = monitor["Display Identifier"] as? String,
                      id.caseInsensitiveCompare(displayKey) == .orderedSame,
                      let active = monitor["Current Space"] as? [String: Any] else { continue }
                var keys = [String]()
                if let uuid = active["uuid"] as? String { keys.append(uuid) }
                if let id = active["ManagedSpaceID"] as? NSNumber { keys.append(id.stringValue) }
                if !keys.isEmpty { return keys }
            }
        }
        return []
    }
}

@MainActor
final class SystemWallpaperWatcher: NSObject {
    private let url: URL
    private let onChange: ([CGDirectDisplayID: SystemWallpaperSelection]) -> Void
    private var timer: Timer?
    private var signature: FileSignature?
    private var store: SystemWallpaperStore?
    private var previous: [CGDirectDisplayID: DesktopWallpaperRecord]?
    private var lastOutput: [CGDirectDisplayID: SystemWallpaperSelection]?

    private struct FileSignature: Equatable {
        let inode: UInt64
        let size: UInt64
        let modified: Date
    }

    init(storeURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist"),
         onChange: @escaping ([CGDirectDisplayID: SystemWallpaperSelection]) -> Void) {
        url = storeURL
        self.onChange = onChange
    }

    func start() {
        guard timer == nil else { return }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(spaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        let timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer.tolerance = 0.4
        self.timer = timer
        refresh()
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        timer?.invalidate()
        timer = nil
        signature = nil
        store = nil
        previous = nil
        lastOutput = nil
    }

    @objc private func spaceChanged() { refresh() }

    func refresh() {
        guard timer != nil else { return }
        // macOS can replace the file atomically. Check metadata by path and keep
        // the last valid store if it is temporarily missing or unreadable.
        if let attr = try? FileManager.default.attributesOfItem(atPath: url.path),
           let inode = attr[.systemFileNumber] as? NSNumber, let size = attr[.size] as? NSNumber,
           let modified = attr[.modificationDate] as? Date {
            let stamp = FileSignature(inode: inode.uint64Value, size: size.uint64Value, modified: modified)
            if signature != stamp, let data = try? Data(contentsOf: url), let fresh = SystemWallpaperStore(data: data) {
                store = fresh
                signature = stamp
            }
        }
        var monitors = [[String: Any]]()
        if store?.hasSpaces == true,
           let configuration = CFPreferencesCopyAppValue("SpacesDisplayConfiguration" as CFString, "com.apple.spaces" as CFString) as? [String: Any],
           let management = configuration["Management Data"] as? [String: Any] {
            monitors = management["Monitors"] as? [[String: Any]] ?? []
        }
        var records = [CGDirectDisplayID: DesktopWallpaperRecord]()
        var selections = [CGDirectDisplayID: SystemWallpaperSelection]()
        let mainID = CGMainDisplayID()
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let id = number.uint32Value
            var displayKeys = [String]()
            if let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() {
                displayKeys.append(CFUUIDCreateString(nil, uuid) as String)
            }
            if id == mainID { displayKeys.append("Main") }
            displayKeys.append(number.stringValue)
            let spaceKeys = SystemWallpaperStore.spaceIDs(monitors: monitors, displayKeys: displayKeys)
            let record = store?.record(displayKeys: displayKeys, spaceKeys: spaceKeys) ?? .system
            records[id] = record
            if record.selection == .system,
               let movie = BuiltInDynamicMovie.url(provider: record.provider, configuration: record.configuration,
                   options: record.options, portrait: screen.frame.height > screen.frame.width,
                   darkAppearance: NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) {
                selections[id] = .movie(movie)
            } else {
                selections[id] = record.selection
            }
        }
        guard records != previous || selections != lastOutput else { return }
        previous = records
        lastOutput = selections
        onChange(selections)
    }
}

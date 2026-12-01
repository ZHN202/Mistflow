import AppKit
import AVFoundation
import UniformTypeIdentifiers

@MainActor
final class DesktopMovie {
    let window: NSWindow
    let player = AVQueuePlayer()
    let looper: AVPlayerLooper

    init(screen: NSScreen, asset: AVURLAsset, paused: Bool) {
        player.isMuted = true
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: asset))
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspectFill
        let view = NSView()
        view.wantsLayer = true
        view.layer = layer

        window = NSWindow(contentRect: screen.frame, styleMask: .borderless,
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.animationBehavior = .none
        window.contentView = view
        window.setFrame(screen.frame, display: false)
        window.orderFrontRegardless()
        if !paused { player.play() }
    }

    func close() {
        player.pause()
        looper.disableLooping()
        window.close()
    }
}

@main
@MainActor
final class MistflowApp: NSObject, NSApplicationDelegate {
    private let library = SystemAerials()
    private lazy var watcher = SystemWallpaperWatcher { [weak self] selections in
        guard let self else { return }
        manualMovie = nil
        systemSelections = selections
        reconcile()
    }
    private var systemSelections: [CGDirectDisplayID: SystemWallpaperSelection] = [:]
    private var desired: [CGDirectDisplayID: SystemWallpaperSelection] = [:]
    private var desktops: [CGDirectDisplayID: DesktopMovie] = [:]
    private var tasks: [SystemWallpaperSelection: Task<Void, Never>] = [:]
    private var failures: [SystemWallpaperSelection: String] = [:]
    private var manualMovie: URL?
    private var paused = false
    private var statusItem: NSStatusItem!
    private let info = NSMenuItem()
    private let follow = NSMenuItem(title: "跟随系统墙纸", action: #selector(followSystem), keyEquivalent: "")
    private let pause = NSMenuItem(title: "暂停播放", action: #selector(togglePlayback), keyEquivalent: "")

    static func main() {
        let app = NSApplication.shared
        let delegate = MistflowApp()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "映岚"
        statusItem.button?.toolTip = "映岚 · 跟随系统墙纸"
        let menu = NSMenu()
        menu.autoenablesItems = false
        info.isEnabled = false
        menu.addItem(info)
        menu.addItem(.separator())
        follow.target = self
        menu.addItem(follow)
        let settings = menu.addItem(withTitle: "更换系统墙纸…", action: #selector(openWallpaperSettings), keyEquivalent: "")
        settings.target = self
        let picker = menu.addItem(withTitle: "选择本地视频…", action: #selector(chooseMovie), keyEquivalent: "")
        picker.target = self
        pause.target = self
        menu.addItem(pause)
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "退出映岚", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        statusItem.menu = menu
        refreshMenu()
        watcher.start()
        if CommandLine.arguments.contains("--show-system-wallpaper") { openWallpaperSettings() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusItem?.button?.performClick(nil)
        return false
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        guard statusItem != nil else { return }
        watcher.refresh()
        reconcile()
    }

    @objc private func followSystem() {
        manualMovie = nil
        paused = false
        watcher.refresh()
        reconcile()
        desktops.values.forEach { $0.player.play() }
    }

    @objc private func openWallpaperSettings() {
        followSystem()
        if let url = URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension"),
           NSWorkspace.shared.open(url) { return }
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            NSWorkspace.shared.openApplication(at: app, configuration: .init())
        }
    }

    @objc private func chooseMovie() {
        let picker = NSOpenPanel()
        picker.prompt = "播放"
        picker.message = "选择本地视频。下次更换系统墙纸时会恢复跟随。"
        picker.allowedContentTypes = [.movie]
        picker.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        if picker.runModal() == .OK, let url = picker.url {
            manualMovie = url
            paused = false
            reconcile()
            desktops.values.forEach { $0.player.play() }
        }
    }

    private var screens: [CGDirectDisplayID: NSScreen] {
        var result: [CGDirectDisplayID: NSScreen] = [:]
        for screen in NSScreen.screens {
            if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                result[id.uint32Value] = screen
            }
        }
        return result
    }

    private func reconcile() {
        let connected = screens
        var next: [CGDirectDisplayID: SystemWallpaperSelection] = [:]
        for id in connected.keys {
            let selection = manualMovie.map(SystemWallpaperSelection.movie) ?? systemSelections[id] ?? .system
            if selection != .system { next[id] = selection }
        }
        for id in Array(desktops.keys) {
            if desired[id] != next[id] {
                desktops.removeValue(forKey: id)?.close()
            } else if let screen = connected[id] {
                desktops[id]?.window.setFrame(screen.frame, display: true)
            }
        }
        if desired != next && paused {
            paused = false
            desktops.values.forEach { $0.player.play() }
        }
        desired = next
        let wanted = Set(next.values)
        for source in Array(tasks.keys) where !wanted.contains(source) {
            tasks.removeValue(forKey: source)?.cancel()
        }
        failures = failures.filter { wanted.contains($0.key) }
        for (id, source) in next where desktops[id] == nil && tasks[source] == nil {
            tasks[source] = Task { await self.play(source) }
        }
        refreshMenu()
    }

    private func play(_ source: SystemWallpaperSelection) async {
        var retrySeconds: UInt64 = 3
        while !Task.isCancelled {
            do {
                let url: URL
                switch source {
                case .aerial(let id): url = try await library.movieURL(for: id)
                case .movie(let file): url = file
                case .system: return
                }
                let asset = AVURLAsset(url: url)
                let duration = try await asset.load(.duration)
                let tracks = try await asset.loadTracks(withMediaType: .video)
                guard duration.seconds.isFinite, duration.seconds > 0, !tracks.isEmpty,
                      try await asset.load(.isPlayable) else {
                    throw NSError(domain: "Mistflow", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "文件中没有可播放的视频轨道。"])
                }
                try Task.checkCancellation()
                for (id, screen) in screens where desired[id] == source && desktops[id] == nil {
                    desktops[id] = DesktopMovie(screen: screen, asset: asset, paused: paused)
                }
                tasks[source] = nil
                failures[source] = nil
                refreshMenu()
                return
            } catch {
                guard !Task.isCancelled else { return }
                failures[source] = error.localizedDescription
                refreshMenu()
                // macOS may still be downloading the selection, or the network may be offline.
                do { try await Task.sleep(nanoseconds: retrySeconds * 1_000_000_000) }
                catch { return }
                retrySeconds = min(retrySeconds * 2, 120)
            }
        }
    }

    @objc private func togglePlayback() {
        paused.toggle()
        for desktop in desktops.values {
            if paused { desktop.player.pause() } else { desktop.player.play() }
        }
        refreshMenu()
    }

    private func refreshMenu() {
        follow.state = manualMovie == nil ? .on : .off
        pause.isHidden = desktops.isEmpty
        pause.title = paused ? "继续播放" : "暂停播放"
        info.toolTip = failures.values.first
        if !failures.isEmpty { info.title = "视频暂不可用，稍后重试" }
        else if !tasks.isEmpty { info.title = "正在准备所选视频…" }
        else if desktops.isEmpty { info.title = "正在显示系统墙纸" }
        else if paused { info.title = "视频已暂停" }
        else { info.title = manualMovie == nil ? "正在播放系统所选视频" : "正在播放本地视频" }
    }
}

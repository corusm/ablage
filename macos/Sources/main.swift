import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ImageIO
import Carbon
import QuickLookThumbnailing
import Combine

// MARK: - Model

enum TargetKind: String, Codable { case folder, app, script, shortcut }

struct Target: Codable, Identifiable, Hashable {
    var id = UUID()
    var kind: TargetKind
    var path: String
    var url: URL { URL(fileURLWithPath: path) }
    var name: String {
        if kind == .shortcut { return path }
        if kind == .script { return url.deletingPathExtension().lastPathComponent }
        return FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "")
    }
}

final class AppModel: ObservableObject {
    @Published var targets: [Target] = [] { didSet { save() } }
    /// Parked files. Saved, so the shelf survives restarts and updates.
    @Published var shelf: [URL] = (UserDefaults.standard.stringArray(forKey: "shelf") ?? [])
        .filter { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) } {
        didSet { UserDefaults.standard.set(shelf.map(\.path), forKey: "shelf") }
    }
    @Published var status: String = "Drop files onto a tile"
    /// Cloud upload accounts (Nextcloud/ownCloud, pCloud); their secrets live in the Keychain.
    @Published var cloudAccounts: [CloudAccount] = AppModel.loadCloudAccounts() { didSet { saveCloudAccounts() } }
    var closePanel: () -> Void = {}
    var hidePanelForModal: () -> Void = {}
    var onNewScreenshot: (URL) -> Void = { _ in }
    @Published var availableShortcuts: [String] = []
    let updater = Updater()
    /// Global shortcut that opens Ablage; nil = turned off.
    @Published var shortcut: Shortcut? = Shortcut.load() { didSet { Shortcut.save(shortcut) } }
    /// While true, the next key press in the panel becomes the new shortcut.
    @Published var recordingShortcut = false
    @Published var screenshotsToShelf: Bool = UserDefaults.standard.bool(forKey: "screenshotsToShelf") {
        didSet { UserDefaults.standard.set(screenshotsToShelf, forKey: "screenshotsToShelf"); updateScreenshotWatch() }
    }
    private var screenshotQuery: NSMetadataQuery?
    private let launchDate = Date()

    init() {
        if let data = UserDefaults.standard.data(forKey: "targets"),
           let t = try? JSONDecoder().decode([Target].self, from: data) {
            targets = t.filter { $0.kind == .shortcut || FileManager.default.fileExists(atPath: $0.path) }
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            targets = ["Desktop", "Documents", "Downloads"].map {
                Target(kind: .folder, path: home.appendingPathComponent($0).path)
            }
        }
        refreshShortcuts()
        updateScreenshotWatch()
    }

    // MARK: Shortcuts & scripts

    func refreshShortcuts() {
        DispatchQueue.global(qos: .utility).async {
            let (code, out) = runProcess("/usr/bin/shortcuts", ["list"])
            let names = code == 0 ? out.split(separator: "\n").map(String.init).filter { !$0.isEmpty }.sorted() : []
            DispatchQueue.main.async { self.availableShortcuts = names }
        }
    }

    func runScript(_ urls: [URL], _ t: Target) {
        status = "Running \(t.name) …"
        DispatchQueue.global(qos: .userInitiated).async {
            let isExec = FileManager.default.isExecutableFile(atPath: t.path)
            let (code, out) = isExec ? runProcess(t.path, urls.map(\.path))
                                     : runProcess("/bin/zsh", [t.path] + urls.map(\.path))
            self.finish(code: code, output: out, name: t.name)
        }
    }

    func runShortcut(_ urls: [URL], _ t: Target) {
        status = "Running shortcut “\(t.name)” …"
        DispatchQueue.global(qos: .userInitiated).async {
            var args = ["run", t.path]
            for u in urls { args += ["--input-path", u.path] }
            let (code, out) = runProcess("/usr/bin/shortcuts", args)
            self.finish(code: code, output: out, name: t.name)
        }
    }

    /// Shows the last output line; if it looks like a URL it is copied to the clipboard.
    private func finish(code: Int32, output: String, name: String) {
        let last = output.split(separator: "\n").last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        if code != 0 { report("\(name) failed: \(last.isEmpty ? "exit code \(code)" : last)", close: false); return }
        if last.hasPrefix("http://") || last.hasPrefix("https://") {
            DispatchQueue.main.async {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(last, forType: .string)
            }
            report("Link copied: \(last)")
        } else {
            report(last.isEmpty ? "\(name) done" : last)
        }
    }

    // MARK: Screenshots

    private var screenshotSource: DispatchSourceFileSystemObject?
    private var knownFiles: Set<String> = []
    private var screenshotDir: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")

    /// Folder macOS saves screenshots to (setting from com.apple.screencapture).
    private func currentScreenshotDir() -> URL {
        if let loc = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"), !loc.isEmpty {
            return URL(fileURLWithPath: (loc as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
    }

    private func listDir() -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: screenshotDir.path)) ?? [])
    }

    private func updateScreenshotWatch() {
        screenshotSource?.cancel()
        screenshotSource = nil
        guard screenshotsToShelf else { return }
        screenshotDir = currentScreenshotDir()
        knownFiles = listDir()
        let fd = open(screenshotDir.path, O_EVTONLY)
        guard fd >= 0 else { status = "Screenshot folder not readable"; return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        src.setEventHandler { [weak self] in
            // macOS writes a hidden temp file first and renames it – wait a moment.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self?.scanForScreenshots() }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        screenshotSource = src
    }

    private func scanForScreenshots() {
        let now = listDir()
        let added = now.subtracting(knownFiles).filter { !$0.hasPrefix(".") }
        knownFiles = now
        checkCaptures(added.sorted().map { screenshotDir.appendingPathComponent($0) }, attempt: 0)
    }

    /// Screenshots carry kMDItemIsScreenCapture, screen recordings kMDItemIsScreenRecording.
    /// macOS sometimes tags a file a moment after it appears, so untagged files are checked again a few times.
    private func checkCaptures(_ urls: [URL], attempt: Int) {
        func has(_ u: URL, _ name: String) -> Bool { getxattr(u.path, name, nil, 0, 0, 0) >= 0 }
        let recordings = urls.filter { has($0, "com.apple.metadata:kMDItemIsScreenRecording") }
        let captures = urls.filter { has($0, "com.apple.metadata:kMDItemIsScreenCapture") || recordings.contains($0) }
        let pending = urls.filter { !captures.contains($0) && FileManager.default.fileExists(atPath: $0.path) }
        if !pending.isEmpty, attempt < 5 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.checkCaptures(pending, attempt: attempt + 1) }
        }
        guard !captures.isEmpty else { return }
        addToShelf(captures)
        status = recordings.count == captures.count ? "Screen recording added to shelf" : "Screenshot added to shelf"
        onNewScreenshot(captures.last!)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(targets) { UserDefaults.standard.set(data, forKey: "targets") }
    }

    // MARK: Tile order

    static let builtinTiles = ["airdrop", "zip", "resize", "copypath", "pdf", "convert"]
    @Published var tileOrder: [String] = UserDefaults.standard.stringArray(forKey: "tileOrder") ?? [] {
        didSet { UserDefaults.standard.set(tileOrder, forKey: "tileOrder") }
    }

    // MARK: Add-ons

    /// PDF Workshop: off by default, turned on in + → Add-ons.
    @Published var pdfWorkshop = UserDefaults.standard.bool(forKey: "addon.pdfWorkshop") {
        didSet { UserDefaults.standard.set(pdfWorkshop, forKey: "addon.pdfWorkshop") }
    }
    var openWorkshop: ([URL]) -> Void = { _ in }

    /// Videos → MP4: new WebM/MKV/AVI … in the watched folder become MP4 automatically.
    @Published var autoMP4 = UserDefaults.standard.bool(forKey: "addon.autoMP4") {
        didSet { UserDefaults.standard.set(autoMP4, forKey: "addon.autoMP4"); updateVideoWatch() }
    }
    @Published var autoMP4Trash = UserDefaults.standard.bool(forKey: "addon.autoMP4Trash") {
        didSet { UserDefaults.standard.set(autoMP4Trash, forKey: "addon.autoMP4Trash"); videoWatcher.trashOriginals = autoMP4Trash }
    }
    @Published var autoMP4Folder: URL = UserDefaults.standard.url(forKey: "addon.autoMP4Folder")
        ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0] {
        didSet { UserDefaults.standard.set(autoMP4Folder, forKey: "addon.autoMP4Folder"); updateVideoWatch() }
    }
    let videoWatcher = VideoWatcher()

    func updateVideoWatch() {
        videoWatcher.trashOriginals = autoMP4Trash
        guard autoMP4 else { videoWatcher.stop(); return }
        guard ffmpegPath() != nil else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("brew install ffmpeg", forType: .string)
            status = "Videos → MP4 needs ffmpeg: “brew install ffmpeg” is on the clipboard – run it in Terminal"
            return
        }
        videoWatcher.start(autoMP4Folder)
    }

    func chooseAutoMP4Folder() {
        hidePanelForModal()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = autoMP4Folder
        panel.prompt = "Watch This Folder"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let u = panel.url { autoMP4Folder = u }
    }

    /// Every tile id in display order: the saved order first, anything new at the end.
    var orderedTileIDs: [String] {
        let all = Self.builtinTiles + (pdfWorkshop ? ["pdfworkshop"] : []) + cloudAccounts.map(\.tileID)
            + targets.map { $0.id.uuidString }
        let known = tileOrder.filter(all.contains)
        return known + all.filter { !known.contains($0) }
    }

    /// Moves a tile to where another one is (dragging a tile onto another takes its place).
    func moveTile(_ id: String, to other: String) {
        var ids = orderedTileIDs
        guard id != other, let from = ids.firstIndex(of: id), let to = ids.firstIndex(of: other) else { return }
        ids.remove(at: from)
        ids.insert(id, at: to)
        tileOrder = ids
    }

    func report(_ msg: String, close: Bool = true) {
        DispatchQueue.main.async {
            self.status = msg
            if close { DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.closePanel() } }
        }
    }

    // MARK: Actions

    func drop(_ urls: [URL], on target: Target, copy: Bool) {
        guard !urls.isEmpty else { return }
        switch target.kind {
        case .script: runScript(urls, target)
        case .shortcut: runShortcut(urls, target)
        case .app:
            NSWorkspace.shared.open(urls, withApplicationAt: target.url, configuration: NSWorkspace.OpenConfiguration())
            report("Opened \(urls.count) file(s) in \(target.name)")
        case .folder:
            DispatchQueue.global(qos: .userInitiated).async {
                let fm = FileManager.default
                var ok = 0, errors: [String] = []
                for u in urls {
                    let dest = uniqueURL(target.url.appendingPathComponent(u.lastPathComponent))
                    do {
                        if copy { try fm.copyItem(at: u, to: dest) } else { try fm.moveItem(at: u, to: dest) }
                        ok += 1
                    } catch { errors.append(error.localizedDescription) }
                }
                let verb = copy ? "Copied" : "Moved"
                self.report(errors.isEmpty ? "\(verb) \(ok) file(s) to \(target.name)"
                                           : "Error: \(errors.first!)", close: errors.isEmpty)
                DispatchQueue.main.async { if !copy { self.shelf.removeAll { urls.contains($0) } } }
            }
        }
    }

    func airdrop(_ urls: [URL]) {
        guard let s = NSSharingService(named: .sendViaAirDrop), s.canPerform(withItems: urls) else {
            report("AirDrop not available", close: false); return
        }
        closePanel()
        s.perform(withItems: urls)
    }

    func zip(_ urls: [URL]) {
        guard let first = urls.first else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let dir = first.deletingLastPathComponent()
            let p = Process()
            let out: URL
            if urls.count == 1 {
                out = uniqueURL(dir.appendingPathComponent(first.lastPathComponent + ".zip"))
                p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                p.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", first.path, out.path]
            } else {
                out = uniqueURL(dir.appendingPathComponent("Archive.zip"))
                p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
                p.currentDirectoryURL = dir
                p.arguments = ["-r", "-q", "-X", out.path] + urls.map {
                    $0.deletingLastPathComponent() == dir ? $0.lastPathComponent : $0.path
                }
            }
            do {
                try p.run(); p.waitUntilExit()
                self.report(p.terminationStatus == 0 ? "Created \(out.lastPathComponent)" : "Zip failed",
                            close: p.terminationStatus == 0)
                if p.terminationStatus == 0 { NSWorkspace.shared.activateFileViewerSelecting([out]) }
            } catch { self.report("Error: \(error.localizedDescription)", close: false) }
        }
    }

    func copyPaths(_ urls: [URL]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
        report("Copied \(urls.count) path(s)")
    }

    func shrinkImages(_ urls: [URL]) {
        DispatchQueue.global(qos: .userInitiated).async {
            var n = 0
            for u in urls {
                guard let src = CGImageSourceCreateWithURL(u as CFURL, nil) else { continue }
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1600,
                ]
                guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { continue }
                let base = u.deletingPathExtension().lastPathComponent
                let out = uniqueURL(u.deletingLastPathComponent().appendingPathComponent("\(base)-small.jpg"))
                guard let dst = CGImageDestinationCreateWithURL(out as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { continue }
                CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
                if CGImageDestinationFinalize(dst) { n += 1 }
            }
            self.report(n > 0 ? "Resized \(n) image(s)" : "No images found", close: n > 0)
        }
    }

    func addToShelf(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        for u in urls where !shelf.contains(u) { shelf.append(u) }
        status = "\(shelf.count) file(s) on the shelf"
    }

    func addTarget(kind: TargetKind) {
        hidePanelForModal()
        NSApp.activate(ignoringOtherApps: true)
        let p = NSOpenPanel()
        p.canChooseDirectories = kind == .folder
        p.canChooseFiles = kind != .folder
        p.allowsMultipleSelection = true
        if kind == .app {
            p.allowedContentTypes = [.application]
            p.directoryURL = URL(fileURLWithPath: "/Applications")
        }
        p.prompt = "Add"
        if p.runModal() == .OK {
            for u in p.urls where !targets.contains(where: { $0.path == u.path }) {
                targets.append(Target(kind: kind, path: u.path))
            }
        }
    }

    func addShortcut(_ name: String) {
        if !targets.contains(where: { $0.kind == .shortcut && $0.path == name }) {
            targets.append(Target(kind: .shortcut, path: name))
        }
    }
}

func runProcess(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    p.environment = env
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, error.localizedDescription) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

func uniqueURL(_ u: URL) -> URL {
    let fm = FileManager.default
    let base = u.deletingPathExtension().lastPathComponent, ext = u.pathExtension
    var c = u, i = 2
    while fm.fileExists(atPath: c.path) {
        c = u.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)")
        i += 1
    }
    return c
}

// MARK: - Views

// MARK: - Native style (Apple HIG)
//
// Panel and preview popup float above other apps like a popover, so they use Liquid Glass
// (regular variant) on macOS 26 and the standard popover material before that.
// Everything inside is content: plain system fills, SF Symbols in system colors, no custom gloss.

/// Background for floating surfaces (panel, preview popup).
///
/// The surface draws its own soft shadow in a transparent margin around it: the window
/// shadow is computed from whatever was drawn first and sometimes came out as a
/// rectangle behind the rounded corners.
struct FloatingSurface: ViewModifier {
    static let margin: CGFloat = 24
    var radius: CGFloat = 20

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        surface(content, shape)
            .background(
                // Shadow only outside the shape, so it doesn't tint the translucent glass.
                shape.fill(Color.black)
                    .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
                    .mask(
                        Rectangle().padding(-Self.margin)
                            .overlay(shape.blendMode(.destinationOut))
                            .compositingGroup()
                    )
            )
            .padding(Self.margin)
    }

    @ViewBuilder
    private func surface(_ content: Content, _ shape: RoundedRectangle) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content
                .background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(.separator, lineWidth: 0.5))
        }
    }
}

/// Plain content tile: quiet system fill, accent highlight while something is dragged over it.
struct TileBackground: ViewModifier {
    var highlighted = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        content
            .background(shape.fill(highlighted ? AnyShapeStyle(Color.accentColor.opacity(0.2))
                                               : AnyShapeStyle(.quaternary.opacity(0.6))))
            .overlay(shape.strokeBorder(Color.accentColor, lineWidth: highlighted ? 2 : 0))
    }
}

// MARK: - Drop routing
//
// SwiftUI's .onDrop doesn't receive drops in a floating panel shown mid-drag on macOS 26,
// so the panel's AppKit view takes every drop itself and hands it to the zone under the cursor.
// Zones (tiles, shelf) report their frames with a preference.

struct DropZone: Equatable {
    let id: String
    let frame: CGRect
    let action: (_ urls: [URL], _ option: Bool) -> Void
    static func == (a: DropZone, b: DropZone) -> Bool { a.id == b.id && a.frame == b.frame }
}

struct DropZonesKey: PreferenceKey {
    static let defaultValue: [DropZone] = []
    static func reduce(value: inout [DropZone], nextValue: () -> [DropZone]) { value += nextValue() }
}

@MainActor final class DropRouter: ObservableObject {
    @Published var hovered: String?
    /// The tile a dragged tile would take the place of.
    @Published var reorderTarget: String?
    var zones: [DropZone] = []
    func zone(at p: CGPoint, except id: String? = nil) -> DropZone? {
        zones.first { $0.id != id && $0.frame.contains(p) }
    }
}

extension View {
    /// Marks this view as a drop zone with the given id.
    func dropZone(_ id: String, action: @escaping (_ urls: [URL], _ option: Bool) -> Void) -> some View {
        background(GeometryReader { g in
            Color.clear.preference(key: DropZonesKey.self,
                                   value: [DropZone(id: id, frame: g.frame(in: .named("panel")), action: action)])
        })
    }
}

/// Panel root view: registers for file drags and routes them to the zone under the cursor.
final class PanelHostingView: NSHostingView<AnyView> {
    let router: DropRouter

    init(model: AppModel, router: DropRouter) {
        self.router = router
        super.init(rootView: AnyView(PanelView(model: model).environmentObject(router)))
        registerForDraggedTypes([.fileURL])
    }
    required init(rootView: AnyView) { fatalError() }
    required init?(coder: NSCoder) { fatalError() }

    private func point(_ info: NSDraggingInfo) -> CGPoint {
        let p = convert(info.draggingLocation, from: nil)
        return isFlipped ? p : CGPoint(x: p.x, y: bounds.height - p.y)
    }
    private func update(_ info: NSDraggingInfo) -> NSDragOperation {
        let z = router.zone(at: point(info))
        if router.hovered != z?.id { router.hovered = z?.id }
        return z == nil ? [] : .copy
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { update(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { update(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { router.hovered = nil }
    override func draggingEnded(_ sender: NSDraggingInfo) { router.hovered = nil }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        router.hovered = nil
        guard let z = router.zone(at: point(sender)) else { return false }
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                    options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        let option = NSEvent.modifierFlags.contains(.option)
        DispatchQueue.main.async { z.action(urls, option) }
        return true
    }
}

struct Tile: View {
    let id: String
    let title: String
    var image: NSImage? = nil
    var symbol: String? = nil
    var tint: NSColor = .controlAccentColor
    let onDrop: (_ urls: [URL], _ option: Bool) -> Void
    var onRemove: (() -> Void)? = nil
    /// Called with the id of the tile this one was dragged onto.
    var onReorder: (String) -> Void = { _ in }
    /// Optional click action (most tiles only take drops).
    var onTap: (() -> Void)? = nil
    @EnvironmentObject var router: DropRouter
    @State private var drag: CGSize = .zero
    @State private var dragging = false
    private var zoneID: String { "tile:" + id }
    private var hover: Bool { router.hovered == zoneID || router.reorderTarget == zoneID }

    var body: some View {
        VStack(spacing: 4) {
            Group {
                if let image {
                    Image(nsImage: image).resizable().interpolation(.high)
                        .frame(width: 32, height: 32)
                } else if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 20, weight: .regular))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(Color(nsColor: tint))
                }
            }
            .frame(width: 34, height: 34)
            Text(title).font(.system(size: 10, weight: .medium)).lineLimit(2)
                .multilineTextAlignment(.center).frame(maxWidth: .infinity)
        }
        .padding(6)
        .frame(width: 72, height: 82)
        .modifier(TileBackground(highlighted: hover))
        .animation(.easeOut(duration: 0.15), value: hover)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .dropZone(zoneID, action: onDrop)
        .scaleEffect(dragging ? 1.06 : 1)
        .shadow(color: .black.opacity(dragging ? 0.25 : 0), radius: 8, y: 3)
        .offset(drag)
        .zIndex(dragging ? 1 : 0)
        .gesture(
            DragGesture(minimumDistance: 6, coordinateSpace: .named("panel"))
                .onChanged { v in
                    dragging = true
                    drag = v.translation
                    let target = router.zone(at: v.location, except: zoneID)?.id
                    let t = target?.hasPrefix("tile:") == true ? target : nil
                    if router.reorderTarget != t { router.reorderTarget = t }
                }
                .onEnded { _ in
                    if let t = router.reorderTarget { onReorder(String(t.dropFirst(5))) }
                    router.reorderTarget = nil
                    withAnimation(.spring(duration: 0.3)) { drag = .zero; dragging = false }
                }
        )
        .onTapGesture { onTap?() }
        .contextMenu { if let onRemove { Button("Remove", role: .destructive, action: onRemove) } }
        .help(title)
    }
}

/// Quick Look thumbnail; shows the regular file icon until it is ready.
struct Thumb: View {
    let url: URL
    let size: CGSize
    @State private var image: NSImage?

    var body: some View {
        Image(nsImage: image ?? NSWorkspace.shared.icon(forFile: url.path))
            .resizable().aspectRatio(contentMode: .fit)
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .task(id: url) {
                let req = QLThumbnailGenerator.Request(fileAt: url, size: size,
                    scale: NSScreen.main?.backingScaleFactor ?? 2, representationTypes: .thumbnail)
                if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) {
                    image = rep.nsImage
                }
            }
    }
}

struct ShelfItem: View {
    let url: URL
    var body: some View {
        VStack(spacing: 3) {
            Thumb(url: url, size: CGSize(width: 56, height: 44))
            Text(url.lastPathComponent).font(.system(size: 10)).lineLimit(1).truncationMode(.middle)
        }
        .frame(width: 68)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { NSWorkspace.shared.open(url) }
        .onDrag { NSItemProvider(object: url as NSURL) }
        .help(url.path)
    }
}

struct PanelView: View {
    @ObservedObject var model: AppModel
    @EnvironmentObject var router: DropRouter
    private var shelfHover: Bool { router.hovered == "shelf" }
    let columns = Array(repeating: GridItem(.fixed(72), spacing: 8), count: 5)

    @ViewBuilder
    func tile(_ id: String) -> some View {
        let move: (String) -> Void = { model.moveTile(id, to: $0) }
        switch id {
        case "airdrop": Tile(id: id, title: "AirDrop", symbol: "dot.radiowaves.left.and.right", tint: .systemBlue,
                             onDrop: { u, _ in model.airdrop(u) }, onReorder: move)
        case "zip": Tile(id: id, title: "Create Zip", symbol: "doc.zipper", tint: .systemOrange,
                         onDrop: { u, _ in model.zip(u) }, onReorder: move)
        case "resize": Tile(id: id, title: "Resize Images", symbol: "photo.badge.arrow.down", tint: .systemPink,
                            onDrop: { u, _ in model.shrinkImages(u) }, onReorder: move)
        case "copypath": Tile(id: id, title: "Copy Path", symbol: "link", tint: .systemGray,
                              onDrop: { u, _ in model.copyPaths(u) }, onReorder: move)
        case "pdf": Tile(id: id, title: "Compress PDF", symbol: "arrow.down.doc.fill", tint: .systemRed,
                         onDrop: { u, _ in model.compressPDFs(u) }, onReorder: move)
        case "convert": Tile(id: id, title: "Convert", symbol: "arrow.triangle.2.circlepath", tint: .systemGreen,
                             onDrop: { u, _ in model.showConvertMenu(u) }, onReorder: move)
        case "pdfworkshop": Tile(id: id, title: "PDF Workshop", symbol: "doc.on.doc.fill", tint: .systemIndigo,
                                 onDrop: { u, _ in model.openWorkshop(u) }, onReorder: move,
                                 onTap: { model.openWorkshop([]) })
        default:
            if let a = model.cloudAccounts.first(where: { $0.tileID == id }) {
                Tile(id: id, title: a.name, symbol: "icloud.and.arrow.up.fill", tint: .systemTeal,
                     onDrop: { u, _ in model.upload(u, to: a) },
                     onRemove: { model.removeCloudAccount(a) },
                     onReorder: move)
            } else if let t = model.targets.first(where: { $0.id.uuidString == id }) {
                Tile(id: id, title: t.name,
                     image: t.kind == .shortcut ? nil : NSWorkspace.shared.icon(forFile: t.path),
                     symbol: "square.stack.3d.up.fill", tint: .systemPurple,
                     onDrop: { u, option in model.drop(u, on: t, copy: option) },
                     onRemove: { model.targets.removeAll { $0.id == t.id } },
                     onReorder: move)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 8) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 22, height: 22)
                    Text("Ablage").font(.headline)
                }
                Spacer()
                Menu {
                    Button("Add Folder…") { model.addTarget(kind: .folder) }
                    Button("Add App…") { model.addTarget(kind: .app) }
                    Button("Add Script…") { model.addTarget(kind: .script) }
                    Menu("Add Shortcut") {
                        if model.availableShortcuts.isEmpty { Text("No shortcuts found") }
                        ForEach(model.availableShortcuts, id: \.self) { n in Button(n) { model.addShortcut(n) } }
                    }
                    Divider()
                    Toggle("Add Screenshots & Recordings to Shelf Automatically", isOn: $model.screenshotsToShelf)
                    Menu("Add-ons") {
                        Toggle("PDF Workshop – arrange, rotate, split & merge pages", isOn: $model.pdfWorkshop)
                        Divider()
                        Toggle("Turn New WebM/MKV/AVI Videos into MP4", isOn: $model.autoMP4)
                        Toggle("… and Move the Originals to the Trash", isOn: $model.autoMP4Trash)
                            .disabled(!model.autoMP4)
                        Button("Watched Folder: \(model.autoMP4Folder.lastPathComponent)…") { model.chooseAutoMP4Folder() }
                            .disabled(!model.autoMP4)
                        Divider()
                        Button("Add Cloud for Uploads (Nextcloud, pCloud …)…") { model.addCloudAccount() }
                    }
                    Divider()
                    Toggle("Open at Login", isOn: Binding(
                        get: { LoginItem.isEnabled },
                        set: { model.status = LoginItem.set($0); model.objectWillChange.send() }))
                    Button("Keyboard Shortcut: \(model.shortcut?.display ?? "Off")…") { model.recordingShortcut = true }
                    Divider()
                    Text("Ablage \(model.updater.current)")
                    Button("Check for Updates…") { model.updater.check(manual: true) }
                    Toggle("Install Updates Automatically", isOn: Binding(
                        get: { model.updater.autoInstall },
                        set: { model.updater.autoInstall = $0; model.objectWillChange.send() }))
                    Divider()
                    Button("Quit Ablage") { NSApp.terminate(nil) }
                } label: { Image(systemName: "plus").font(.system(size: 13, weight: .semibold)) }
                .accessibilityLabel("Add or configure")
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }

            UpdateBanner(updater: model.updater)

            if model.recordingShortcut {
                HStack(spacing: 10) {
                    Image(systemName: "keyboard").font(.system(size: 20)).foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Press the new shortcut").font(.subheadline.weight(.semibold))
                        Text("Use ⌘, ⌃ or ⌥ with a key · esc cancels · ⌫ turns it off")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Cancel") { model.recordingShortcut = false }
                }
                .padding(10)
                .background {
                    let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                    shape.fill(Color.accentColor.opacity(0.14))
                        .overlay(shape.strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1))
                }
            }

            Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(model.orderedTileIDs, id: \.self) { id in
                    tile(id)
                }
            }
            .animation(.spring(duration: 0.3), value: model.orderedTileIDs)

            Divider()

            HStack {
                Text("Shelf").font(.subheadline.weight(.semibold))
                Spacer()
                if !model.shelf.isEmpty {
                    Button("Clear") { model.shelf.removeAll() }.buttonStyle(.link).font(.caption)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if model.shelf.isEmpty {
                        Text("Park files here – drag them out again later")
                            .font(.caption).foregroundStyle(.tertiary).frame(maxWidth: .infinity)
                    }
                    ForEach(model.shelf, id: \.self) { ShelfItem(url: $0) }
                }
                .frame(minWidth: 388, minHeight: 62)
            }
            .padding(.vertical, 4)
            .background {
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                ZStack {
                    if shelfHover { shape.fill(Color.accentColor.opacity(0.12)) }
                    shape.strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .foregroundStyle(shelfHover ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                }
            }
            .dropZone("shelf") { u, _ in model.addToShelf(u) }

            HStack {
                Text("Ablage \(model.updater.current)")
                Spacer()
                Text((model.shortcut.map { "\($0.display) opens · " } ?? "") + "⌥ copies · drag tiles to sort")
            }
            .font(.system(size: 10)).foregroundStyle(.tertiary)
            .help("\(model.shortcut?.display ?? "The keyboard shortcut") opens Ablage · hold ⌥ when dropping on a folder to copy instead of move · drag a tile onto another to sort · right-click a tile to remove it")
        }
        .padding(14)
        .frame(width: 420)
        .modifier(FloatingSurface())
        .coordinateSpace(name: "panel")
        .onPreferenceChange(DropZonesKey.self) { zones in MainActor.assumeIsolated { router.zones = zones } }
    }
}

// MARK: - Status item drop target

final class StatusDropView: NSView {
    var onEnter: () -> Void = {}
    var onDropFiles: ([URL]) -> Void = { _ in }
    var onClick: () -> Void = {}

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
        autoresizingMask = [.width, .height]
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { onEnter(); return .copy }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                    options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        onDropFiles(urls)
        return true
    }
    override func mouseDown(with event: NSEvent) { onClick() }
}

struct ScreenshotToast: View {
    let url: URL
    let onOpen: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Thumb(url: url, size: CGSize(width: 240, height: 150))
                .overlay {
                    if (UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie)) == true {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 34)).symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .black.opacity(0.45))
                    }
                }
                .shadow(radius: 2)
                .onDrag { NSItemProvider(object: url as NSURL) }
                .onTapGesture(count: 2) { NSWorkspace.shared.open(url) }
            HStack {
                Label("On the shelf", systemImage: "tray.full.fill").font(.caption.weight(.semibold))
                Spacer()
                Button("Open", action: onOpen).buttonStyle(.link).font(.caption)
            }
            Text("Drag out to use · double-click to preview")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(width: 264)
        .modifier(FloatingSurface(radius: 18))
    }
}

final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    var statusItem: NSStatusItem!
    var panel: FloatingPanel!
    var hosting: PanelHostingView!
    var clickMonitor: Any?
    var hotKey: HotKey?
    var backdrop: NSWindow?
    var toast: FloatingPanel?
    var toastHide: DispatchWorkItem?
    var subscriptions = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let button = statusItem.button!
        button.image = NSImage(systemSymbolName: "tray.and.arrow.down.fill", accessibilityDescription: "Ablage")
        let dropView = StatusDropView(frame: button.bounds)
        dropView.onEnter = { [weak self] in self?.showPanel() }
        dropView.onClick = { [weak self] in self?.togglePanel() }
        dropView.onDropFiles = { [weak self] urls in self?.model.addToShelf(urls); self?.showPanel() }
        button.addSubview(dropView)

        hosting = PanelHostingView(model: model, router: DropRouter())
        panel = FloatingPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false  // FloatingSurface draws the shadow
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = hosting

        model.closePanel = { [weak self] in self?.hidePanel() }
        model.hidePanelForModal = { [weak self] in self?.hidePanel() }
        model.onNewScreenshot = { [weak self] url in self?.flashIcon(); self?.showToast(url) }
        model.updater.onMessage = { [weak self] msg in self?.model.status = msg }
        model.openWorkshop = { [weak self] urls in
            self?.hidePanel()
            WorkshopController.shared.open(adding: urls)
        }
        WorkshopController.shared.onCreated = { [weak self] urls in self?.model.addToShelf(urls) }
        model.videoWatcher.onMessage = { [weak self] msg in self?.model.status = msg }
        model.videoWatcher.onConverted = { [weak self] _, mp4 in
            guard let self else { return }
            self.model.addToShelf([mp4])
            self.model.status = "\(mp4.lastPathComponent) is ready – on the shelf"
            self.flashIcon()
            self.showToast(mp4)
        }
        model.updateVideoWatch()
        model.updater.onChange = { [weak self] in
            // The banner changes the panel's height – re-fit it if it's open.
            DispatchQueue.main.async { if self?.panel.isVisible == true { self?.showPanel() } }
        }
        model.updater.canAutoInstall = { [weak self] in
            guard let self else { return false }
            return !self.panel.isVisible  // the shelf is saved, so a restart keeps it
        }
        model.updater.start()

        // For docs/screenshots: `Ablage --show [files…]` opens the panel with files on the shelf,
        // `Ablage --toast file` shows the screenshot preview, `--dark` forces Dark Mode,
        // `--backdrop image` puts a neutral wallpaper behind the panel.
        let args = CommandLine.arguments
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if let i = args.firstIndex(of: "--backdrop"), i + 1 < args.count, let img = NSImage(contentsOfFile: args[i + 1]) {
            // Neutral wallpaper behind the panel so screenshots don't show the real desktop.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                let front = (self.toast?.isVisible == true ? self.toast!.frame : self.panel.frame)
                let f = front.insetBy(dx: -60, dy: -60)
                let level = (self.toast?.isVisible == true ? self.toast!.level : self.panel.level)
                let w = NSWindow(contentRect: f, styleMask: .borderless, backing: .buffered, defer: false)
                let v = NSImageView(frame: NSRect(origin: .zero, size: f.size))
                v.image = img; v.imageScaling = .scaleAxesIndependently
                w.contentView = v
                w.level = NSWindow.Level(rawValue: level.rawValue - 1)
                w.orderFrontRegardless()
                self.backdrop = w
            }
        }
        // `--install-update` checks and installs right away (for testing the updater).
        if args.contains("--install-update") {
            model.updater.onChange = { [weak self] in
                guard let self else { return }
                if case .idle = self.model.updater.phase { self.model.updater.install() }
                self.showPanel()
            }
            model.updater.check()
        }
        // `--workshop [files…]` opens the PDF Workshop (for docs and testing).
        if let i = args.firstIndex(of: "--workshop") {
            let files = args[(i + 1)...].filter { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { WorkshopController.shared.open(adding: files) }
        }
        // `--add-cloud` opens the "Add Cloud for Uploads" dialog (for docs and testing).
        if args.contains("--add-cloud") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.model.addCloudAccount() }
        }
        if let i = args.firstIndex(of: "--show") {
            model.addToShelf(args[(i + 1)...].filter { !$0.hasPrefix("--") && FileManager.default.fileExists(atPath: $0) }
                .map { URL(fileURLWithPath: $0) })
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.showPanel() }
        } else if let i = args.firstIndex(of: "--toast"), i + 1 < args.count {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.showToast(URL(fileURLWithPath: args[i + 1])) }
        }

        // Global shortcut (⌃⌥D unless changed in the + menu)
        hotKey = HotKey { [weak self] in self?.togglePanel() }
        if let s = model.shortcut, hotKey?.set(s) == false {
            model.status = "\(s.display) is used by another app – pick another shortcut in the + menu"
        }
        // While a new shortcut is being recorded, the old one is off so it can be pressed again.
        model.$recordingShortcut.dropFirst().removeDuplicates().sink { [weak self] recording in
            guard let self else { return }
            if recording { self.hotKey?.set(nil) } else { self.hotKey?.set(self.model.shortcut) }
            DispatchQueue.main.async { if self.panel.isVisible { self.showPanel() } }  // banner changes the height
        }.store(in: &subscriptions)

        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            if self.model.recordingShortcut { self.recordShortcut(e); return nil }
            if e.keyCode == 53 { self.hidePanel(); return nil }
            return e
        }
    }

    func togglePanel() { panel.isVisible ? hidePanel() : showPanel() }

    /// Turns the next key press into the new global shortcut.
    func recordShortcut(_ e: NSEvent) {
        let bare = e.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        if e.keyCode == 53 && bare {
            model.recordingShortcut = false
            model.status = "Shortcut unchanged"
        } else if (e.keyCode == 51 || e.keyCode == 117) && bare {
            model.shortcut = nil
            model.recordingShortcut = false
            model.status = "Keyboard shortcut turned off"
        } else if let s = Shortcut(event: e) {
            if hotKey?.set(s) == true {
                model.shortcut = s
                model.status = "\(s.display) now opens Ablage"
            } else {
                model.status = "\(s.display) is already used by another app"
            }
            model.recordingShortcut = false  // re-registers the (possibly new) shortcut
        } else {
            model.status = "Use ⌘, ⌃ or ⌥ together with a key"
        }
    }

    func showPanel() {
        hideToast()
        guard let bw = statusItem.button?.window else { return }
        let size = hosting.fittingSize
        let screen = bw.screen?.visibleFrame ?? NSScreen.main!.visibleFrame
        let m = FloatingSurface.margin  // transparent shadow margin around the surface
        var x = bw.frame.midX - size.width / 2
        x = min(max(x, screen.minX + 8 - m), screen.maxX - size.width - 8 + m)
        panel.setFrame(NSRect(x: x, y: bw.frame.minY - size.height - 6 + m, width: size.width, height: size.height),
                       display: true)
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            panel.makeKey()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 }
        }
        if clickMonitor == nil {
            clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                self?.hidePanel()
            }
        }
    }

    func showToast(_ url: URL) {
        guard !panel.isVisible, let bw = statusItem.button?.window else { return }
        let host = NSHostingView(rootView: ScreenshotToast(url: url) { [weak self] in
            self?.hideToast(); self?.showPanel()
        })
        let size = host.fittingSize
        let p = toast ?? {
            let p = FloatingPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
            p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
            p.level = .popUpMenu; p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            return p
        }()
        toast = p
        p.contentView = host
        let screen = bw.screen?.visibleFrame ?? NSScreen.main!.visibleFrame
        let m = FloatingSurface.margin
        let x = min(max(bw.frame.midX - size.width / 2, screen.minX + 8 - m), screen.maxX - size.width - 8 + m)
        p.setFrame(NSRect(x: x, y: bw.frame.minY - size.height - 6 + m, width: size.width, height: size.height), display: true)
        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; p.animator().alphaValue = 1 }
        scheduleToastHide()
    }

    /// Fades out after 5 s – stays while the mouse is over it.
    func scheduleToastHide() {
        toastHide?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, let t = self.toast else { return }
            if t.frame.contains(NSEvent.mouseLocation) || NSEvent.pressedMouseButtons != 0 {
                self.scheduleToastHide()
            } else { self.hideToast() }
        }
        toastHide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: w)
    }

    func hideToast() {
        toastHide?.cancel()
        guard let t = toast, t.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; t.animator().alphaValue = 0 }) { t.orderOut(nil) }
    }

    func flashIcon() {
        guard let b = statusItem.button else { return }
        b.image = NSImage(systemSymbolName: "tray.full.fill", accessibilityDescription: "Ablage")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            b.image = NSImage(systemSymbolName: "tray.and.arrow.down.fill", accessibilityDescription: "Ablage")
        }
    }

    func hidePanel() {
        if model.recordingShortcut { model.recordingShortcut = false }
        panel.orderOut(nil)
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
    }
}

@main
struct Main {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        MainMenu.installBase()
        app.run()
    }
}

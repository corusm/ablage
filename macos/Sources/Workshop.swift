import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - PDF Workshop (optional add-on)
//
// A window to work on the pages of one or more PDFs: arrange, rotate, delete, mix,
// split, save. Originals are never changed; results are new files (and land on the shelf).

extension UTType {
    /// Pages dragged inside the workshop (declared in Info.plist by build.sh).
    static let ablagePages = UTType(exportedAs: "local.ablage.pages")
}

/// One page in the workshop: which source document, which page of it, extra rotation.
struct WSPage: Identifiable, Equatable {
    let id: UUID
    let doc: Int
    let index: Int
    var rotation: Int = 0

    init(doc: Int, index: Int, rotation: Int = 0) {
        id = UUID()
        self.doc = doc
        self.index = index
        self.rotation = rotation
    }
}

enum SplitMode: Equatable {
    case everyPage
    case every(Int)
    case atSelection(Set<UUID>)  // every selected page starts a new part
}

/// Page operations without any UI – also used by the tests.
enum PageOps {
    /// Moves the pages with `ids` (keeping their order) in front of `target`
    /// (nil: to the end). Moving onto one of the moved pages changes nothing.
    static func move<T: Identifiable>(_ items: [T], ids: Set<T.ID>, before target: T.ID?) -> [T] {
        if let target, ids.contains(target) { return items }
        let moving = items.filter { ids.contains($0.id) }
        var rest = items.filter { !ids.contains($0.id) }
        let at = target.flatMap { t in rest.firstIndex { $0.id == t } } ?? rest.count
        rest.insert(contentsOf: moving, at: at)
        return rest
    }

    /// Mixes groups page by page: A1 B1 A2 B2 … (e.g. front and back scans).
    /// `reverseSecond` flips the second group first (back sides scanned last to first).
    static func interleave<T>(_ groups: [[T]], reverseSecond: Bool = false) -> [T] {
        var gs = groups
        if reverseSecond, gs.count > 1 { gs[1].reverse() }
        var out: [T] = []
        for i in 0..<(gs.map(\.count).max() ?? 0) {
            for g in gs where i < g.count { out.append(g[i]) }
        }
        return out
    }

    static func split(_ pages: [WSPage], _ mode: SplitMode) -> [[WSPage]] {
        switch mode {
        case .everyPage:
            return pages.map { [$0] }
        case .every(let n):
            let n = max(1, n)
            return stride(from: 0, to: pages.count, by: n).map { Array(pages[$0..<min($0 + n, pages.count)]) }
        case .atSelection(let starts):
            var parts: [[WSPage]] = []
            for p in pages {
                if parts.isEmpty || starts.contains(p.id) { parts.append([]) }
                parts[parts.count - 1].append(p)
            }
            return parts.filter { !$0.isEmpty }
        }
    }
}

final class WorkshopModel: ObservableObject {
    struct Source {
        let url: URL
        let doc: PDFDocument
        var name: String { url.deletingPathExtension().lastPathComponent }
    }

    static let palette: [Color] = [.blue, .orange, .green, .pink, .purple, .teal, .red, .indigo]

    @Published private(set) var sources: [Source] = []
    @Published var pages: [WSPage] = []
    @Published var selection: Set<UUID> = []
    @Published var status = "Drop PDFs or images here"
    @Published private(set) var dirty = false
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    /// Pages being dragged inside the workshop.
    var dragging: Set<UUID> = []
    private var anchor: UUID?
    private var undoStack: [[WSPage]] = []
    private var redoStack: [[WSPage]] = []
    /// Results also go on the shelf.
    var onCreated: ([URL]) -> Void = { _ in }

    // MARK: Sources

    /// Adds PDFs (all pages) and images (one page each), in front of `target` or at the end.
    func add(_ urls: [URL], before target: UUID? = nil) {
        var new: [WSPage] = []
        var skipped: [String] = []
        for url in urls {
            guard let doc = Self.load(url) else { skipped.append(url.lastPathComponent); continue }
            if doc.isLocked { skipped.append(url.lastPathComponent + " (password)"); continue }
            sources.append(Source(url: url, doc: doc))
            let d = sources.count - 1
            new += (0..<doc.pageCount).map { WSPage(doc: d, index: $0) }
        }
        if !new.isEmpty {
            checkpoint()
            pages = PageOps.move(pages + new, ids: Set(new.map(\.id)), before: target)
        }
        status = skipped.isEmpty ? summary : "Can't open: " + skipped.joined(separator: ", ")
    }

    static func load(_ url: URL) -> PDFDocument? {
        if let t = UTType(filenameExtension: url.pathExtension), t.conforms(to: .pdf) {
            return PDFDocument(url: url)
        }
        guard let image = NSImage(contentsOf: url), let page = PDFPage(image: image) else { return nil }
        let doc = PDFDocument()
        doc.insert(page, at: 0)
        return doc
    }

    func color(_ p: WSPage) -> Color { Self.palette[p.doc % Self.palette.count] }
    func pdfPage(_ p: WSPage) -> PDFPage? { sources[p.doc].doc.page(at: p.index) }
    /// "B 3": document letter and original page number.
    func label(_ p: WSPage) -> String {
        let letter = sources.count > 1 ? String(UnicodeScalar(65 + p.doc % 26)!) + " " : ""
        return letter + String(p.index + 1)
    }

    var summary: String {
        if pages.isEmpty { return "Drop PDFs or images here" }
        let docs = sources.count == 1 ? "1 document" : "\(sources.count) documents"
        let sel = selection.isEmpty ? "" : " · \(selection.count) selected"
        return "\(pages.count) pages from \(docs)\(sel)"
    }

    // MARK: Undo

    private func checkpoint() {
        undoStack.append(pages)
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack.removeAll()
        dirty = true
        canUndo = true; canRedo = false
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        redoStack.append(pages)
        pages = last
        selection.formIntersection(Set(pages.map(\.id)))
        canUndo = !undoStack.isEmpty; canRedo = true
        status = summary
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(pages)
        pages = next
        canUndo = true; canRedo = !redoStack.isEmpty
        status = summary
    }

    // MARK: Selection

    func click(_ id: UUID, command: Bool, shift: Bool) {
        if shift, let a = anchor, let i = pages.firstIndex(where: { $0.id == a }),
           let j = pages.firstIndex(where: { $0.id == id }) {
            selection.formUnion(pages[min(i, j)...max(i, j)].map(\.id))
        } else if command {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
            anchor = id
        } else {
            selection = [id]
            anchor = id
        }
        status = summary
    }

    func selectAll() { selection = Set(pages.map(\.id)); status = summary }
    func selectNone() { selection = []; status = summary }

    /// Pages an action works on: the selection, or every page if nothing is selected.
    private var targets: Set<UUID> { selection.isEmpty ? Set(pages.map(\.id)) : selection }

    // MARK: Editing

    func rotate(_ degrees: Int) {
        guard !pages.isEmpty else { return }
        checkpoint()
        let t = targets
        for i in pages.indices where t.contains(pages[i].id) {
            pages[i].rotation = ((pages[i].rotation + degrees) % 360 + 360) % 360
        }
    }

    func deleteSelected() {
        guard !selection.isEmpty else { return }
        checkpoint()
        pages.removeAll { selection.contains($0.id) }
        selection = []
        status = summary
    }

    func reverse() {
        guard pages.count > 1 else { return }
        checkpoint()
        pages.reverse()
    }

    /// Mixes the documents page by page in their current order.
    func interleave(reverseSecond: Bool) {
        guard sources.count > 1 else { status = "Add a second document to mix"; return }
        checkpoint()
        let groups = Dictionary(grouping: pages, by: \.doc).sorted { $0.key < $1.key }.map(\.value)
        pages = PageOps.interleave(groups, reverseSecond: reverseSecond)
        status = "Mixed \(groups.count) documents page by page"
    }

    // MARK: Drag to reorder

    func beginDrag(_ id: UUID) {
        if !selection.contains(id) { selection = [id]; anchor = id }
        dragging = selection
        checkpoint()
    }

    /// Live reordering: the dragged pages take the place of the page under the pointer
    /// (after it when moving forward, before it when moving back).
    func dragOver(_ target: UUID) {
        guard !dragging.isEmpty, !dragging.contains(target),
              let a = pages.firstIndex(where: { dragging.contains($0.id) }),
              let b = pages.firstIndex(where: { $0.id == target }) else { return }
        let before: UUID? = a < b ? (b + 1 < pages.count ? pages[b + 1].id : nil) : target
        pages = PageOps.move(pages, ids: dragging, before: before)
    }

    func endDrag() { dragging = [] }

    // MARK: Output

    func document(_ list: [WSPage]) -> PDFDocument {
        let out = PDFDocument()
        for p in list {
            guard let page = pdfPage(p)?.copy() as? PDFPage else { continue }
            page.rotation = (page.rotation + p.rotation) % 360
            out.insert(page, at: out.pageCount)
        }
        return out
    }

    func write(_ list: [WSPage], to url: URL) throws {
        guard document(list).write(to: url) else {
            throw NSError(domain: "Ablage", code: 1, userInfo: [NSLocalizedDescriptionKey: "Couldn't write \(url.lastPathComponent)"])
        }
    }

    var baseName: String { sources.first?.name ?? "Pages" }
    var baseFolder: URL {
        sources.first?.url.deletingLastPathComponent()
            ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
    }

    /// Selected pages as a temporary PDF, for dragging them out of the window.
    func exportTemp(_ ids: Set<UUID>) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Ablage Workshop", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let list = pages.filter { ids.contains($0.id) }
        let url = uniqueURL(dir.appendingPathComponent("\(baseName) – \(list.count == 1 ? "page" : "pages").pdf"))
        try write(list, to: url)
        return url
    }

    func save(selectedOnly: Bool) {
        let list = selectedOnly ? pages.filter { selection.contains($0.id) } : pages
        guard !list.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = baseFolder
        panel.nameFieldStringValue = "\(baseName) \(selectedOnly ? "selection" : "edited").pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try write(list, to: url)
            if !selectedOnly { dirty = false }
            status = "Saved \(url.lastPathComponent) (\(list.count) pages) – also on the shelf"
            onCreated([url])
        } catch { status = error.localizedDescription }
    }

    func split(_ mode: SplitMode) {
        let parts = PageOps.split(pages, mode)
        guard parts.count > 1 else { status = "That gives only one part – nothing to split"; return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = baseFolder
        panel.prompt = "Save \(parts.count) Parts Here"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        var urls: [URL] = []
        do {
            for (i, part) in parts.enumerated() {
                let url = uniqueURL(folder.appendingPathComponent("\(baseName) part \(i + 1).pdf"))
                try write(part, to: url)
                urls.append(url)
            }
            status = "Split into \(urls.count) files – also on the shelf"
            onCreated(urls)
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        } catch { status = error.localizedDescription }
    }

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.pdf, .image]
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }
}

// MARK: - Views

/// Renders page thumbnails off the main thread and keeps them.
final class ThumbCache: ObservableObject {
    @Published private var images: [String: NSImage] = [:]
    private var pending: Set<String> = []

    func image(_ m: WorkshopModel, _ p: WSPage) -> NSImage? {
        let key = "\(p.doc)-\(p.index)"
        if let img = images[key] { return img }
        guard !pending.contains(key), let page = m.pdfPage(p) else { return nil }
        pending.insert(key)
        DispatchQueue.global(qos: .userInitiated).async {
            let img = page.thumbnail(of: CGSize(width: 320, height: 320), for: .cropBox)
            DispatchQueue.main.async { self.images[key] = img; self.pending.remove(key) }
        }
        return nil
    }
}

struct PageCell: View {
    @ObservedObject var model: WorkshopModel
    @ObservedObject var thumbs: ThumbCache
    let page: WSPage
    let number: Int

    var body: some View {
        let selected = model.selection.contains(page.id)
        VStack(spacing: 6) {
            ZStack {
                if let img = thumbs.image(model, page) {
                    Image(nsImage: img).resizable().scaledToFit()
                        .background(Color.white)
                        .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                        .rotationEffect(.degrees(Double(page.rotation)))
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: 140, height: 140)
            .animation(.easeOut(duration: 0.2), value: page.rotation)
            HStack(spacing: 5) {
                Circle().fill(model.color(page)).frame(width: 8, height: 8)
                Text("\(number)").font(.system(size: 11, weight: .semibold)).monospacedDigit()
                Text(model.label(page)).font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .background {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            shape.fill(selected ? Color.accentColor.opacity(0.18) : Color.clear)
                .overlay(shape.strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 2))
        }
        .contentShape(Rectangle())
        .opacity(model.dragging.contains(page.id) ? 0.4 : 1)
        .help("\(model.sources[page.doc].name) – page \(page.index + 1)")
        .onTapGesture {
            let f = NSEvent.modifierFlags
            model.click(page.id, command: f.contains(.command), shift: f.contains(.shift))
        }
        .onDrag {
            model.beginDrag(page.id)
            let ids = model.dragging
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: UTType.ablagePages.identifier,
                                                visibility: .ownProcess) { done in done(Data(), nil); return nil }
            // Dropped outside (Finder, Mail …): the pages as a new PDF.
            provider.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [],
                                                visibility: .all) { done in
                do { done(try model.exportTemp(ids), false, nil) } catch { done(nil, false, error) }
                return nil
            }
            provider.suggestedName = "\(model.baseName) pages.pdf"
            return provider
        }
        .onDrop(of: [.ablagePages, .fileURL], delegate: PageDrop(model: model, target: page.id))
    }
}

/// Reorders while dragging pages over others; adds dropped files in front of the page.
struct PageDrop: DropDelegate {
    let model: WorkshopModel
    let target: UUID?

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.ablagePages, .fileURL]) }

    func dropEntered(info: DropInfo) {
        guard let target, info.hasItemsConforming(to: [.ablagePages]) else { return }
        withAnimation(.easeInOut(duration: 0.2)) { model.dragOver(target) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: info.hasItemsConforming(to: [.ablagePages]) ? .move : .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        if info.hasItemsConforming(to: [.ablagePages]) {
            model.endDrag()
            return true
        }
        let providers = info.itemProviders(for: [.fileURL])
        var urls: [URL] = []
        let group = DispatchGroup()
        for p in providers {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { DispatchQueue.main.async { urls.append(url) } }
                group.leave()
            }
        }
        group.notify(queue: .main) { model.add(urls, before: target) }
        return true
    }
}

struct WorkshopView: View {
    @ObservedObject var model: WorkshopModel
    @StateObject private var thumbs = ThumbCache()

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if model.pages.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "doc.on.doc").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text("Drop PDFs or images here").font(.title3)
                    Button("Choose Files…") { model.chooseFiles() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onDrop(of: [.fileURL], delegate: PageDrop(model: model, target: nil))
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 158), spacing: 12)], spacing: 12) {
                        ForEach(Array(model.pages.enumerated()), id: \.element.id) { i, page in
                            PageCell(model: model, thumbs: thumbs, page: page, number: i + 1)
                        }
                    }
                    .padding(16)
                }
                .background(Color(nsColor: .underPageBackgroundColor))
                .onTapGesture { model.selectNone() }
                .onDrop(of: [.ablagePages, .fileURL], delegate: PageDrop(model: model, target: nil))
            }
            Divider()
            HStack {
                Text(model.status).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Text("Drag pages to arrange · drag them out to save them as a PDF")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
        }
        .frame(minWidth: 720, minHeight: 480)
    }

    /// Small dialog for "split every n pages".
    private func askNumber() -> Int? {
        let alert = NSAlert()
        alert.messageText = "Split every how many pages?"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
        field.stringValue = "3"
        alert.accessoryView = field
        alert.addButton(withTitle: "Split")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn, let n = Int(field.stringValue), n > 0 else { return nil }
        return n
    }

    private var toolbar: some View {
        let none = model.pages.isEmpty
        return HStack(spacing: 8) {
            Button { model.chooseFiles() } label: { Label("Add", systemImage: "plus") }
                .keyboardShortcut("o")
                .help("Add PDFs or images (⌘O)")
            Divider().frame(height: 18)
            Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .keyboardShortcut("z").disabled(!model.canUndo).help("Undo (⌘Z)")
            Button { model.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!model.canRedo).help("Redo (⇧⌘Z)")
            Divider().frame(height: 18)
            Button { model.rotate(-90) } label: { Image(systemName: "rotate.left") }
                .keyboardShortcut("l").disabled(none).help("Rotate left (⌘L) – selected pages, or all")
            Button { model.rotate(90) } label: { Image(systemName: "rotate.right") }
                .keyboardShortcut("r").disabled(none).help("Rotate right (⌘R) – selected pages, or all")
            Button { model.deleteSelected() } label: { Image(systemName: "trash") }
                .keyboardShortcut(.delete, modifiers: []).disabled(model.selection.isEmpty).help("Delete selected pages (⌫)")
            Menu {
                Button("Mix Documents Page by Page") { model.interleave(reverseSecond: false) }
                Button("Mix, Second Document Backwards (Duplex Scan)") { model.interleave(reverseSecond: true) }
                Divider()
                Button("Reverse Page Order") { model.reverse() }
            } label: { Label("Arrange", systemImage: "arrow.left.arrow.right") }
                .disabled(none).fixedSize()
            Menu {
                Button("Into Single Pages") { model.split(.everyPage) }
                ForEach([2, 5, 10], id: \.self) { n in Button("Every \(n) Pages") { model.split(.every(n)) } }
                Button("Every … Pages…") { if let n = askNumber() { model.split(.every(n)) } }
                Divider()
                Button("At Selected Pages") { model.split(.atSelection(model.selection)) }
                    .disabled(model.selection.isEmpty)
            } label: { Label("Split", systemImage: "scissors") }
                .disabled(none).fixedSize()
            Spacer()
            Button("Select All") { model.selectAll() }.keyboardShortcut("a").disabled(none)
            Button("Export Selection…") { model.save(selectedOnly: true) }
                .keyboardShortcut("e").disabled(model.selection.isEmpty)
            Button("Save as PDF…") { model.save(selectedOnly: false) }
                .keyboardShortcut("s").buttonStyle(.borderedProminent).disabled(none)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

// MARK: - Window

/// Opens the workshop in its own window. While it's open Ablage shows in the Dock
/// (so it can go fullscreen and be found with ⌘Tab); afterwards it's a menu bar app again.
final class WorkshopController: NSObject, NSWindowDelegate {
    static let shared = WorkshopController()
    private var window: NSWindow?
    private var model: WorkshopModel?
    var onCreated: ([URL]) -> Void = { _ in }

    func open(adding urls: [URL] = []) {
        if window == nil {
            let m = WorkshopModel()
            m.onCreated = { [weak self] in self?.onCreated($0) }
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "PDF Workshop"
            w.contentView = NSHostingView(rootView: WorkshopView(model: m))
            w.collectionBehavior = [.fullScreenPrimary]
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            w.setFrameAutosaveName("PDF Workshop")
            window = w
            model = m
        }
        if !urls.isEmpty { model?.add(urls) }
        NSApp.setActivationPolicy(.regular)
        installMenu()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let m = model, m.dirty, !m.pages.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = "Save the arranged pages before closing?"
        alert.informativeText = "Your original files are unchanged either way."
        alert.addButton(withTitle: "Save as PDF…")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don't Save")
        switch alert.runModal() {
        case .alertFirstButtonReturn: m.save(selectedOnly: false); return !m.dirty
        case .alertSecondButtonReturn: return false
        default: return true
        }
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        model = nil
        NSApp.mainMenu = nil
        NSApp.setActivationPolicy(.accessory)
    }

    /// Minimal menu bar while the workshop is open (close, fullscreen, quit).
    private func installMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(), app = NSMenu()
        app.addItem(withTitle: "Quit Ablage", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = app
        main.addItem(appItem)
        let fileItem = NSMenuItem(), file = NSMenu(title: "File")
        file.addItem(withTitle: "Close Workshop", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = file
        main.addItem(fileItem)
        let viewItem = NSMenuItem(), view = NSMenu(title: "View")
        let fs = view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fs.keyEquivalentModifierMask = [.command, .control]
        viewItem.submenu = view
        main.addItem(viewItem)
        NSApp.mainMenu = main
    }
}

import AppKit
import PDFKit
import Quartz
import AVFoundation
import UniformTypeIdentifiers
import ImageIO

// MARK: - Helpers

struct ConvertError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

final class MenuAction: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

func disabledItem(_ title: String) -> NSMenuItem {
    let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    i.isEnabled = false
    return i
}

enum FileCategory { case image, video, audio, pdf, document, other }

let documentExtensions: Set<String> = ["txt", "rtf", "html", "htm", "doc", "docx", "odt", "wordml", "webarchive"]
/// Formats AVFoundation can't read – only convertible with ffmpeg.
let ffmpegOnlyVideo: Set<String> = ["mkv", "webm", "avi", "flv", "wmv", "mpg", "mpeg", "ts", "m2ts", "mts",
                                    "3gp", "ogv", "vob", "divx", "asf", "rm", "rmvb"]
let ffmpegOnlyAudio: Set<String> = ["ogg", "oga", "opus", "flac", "wma", "ape", "mka", "ac3", "dts", "amr"]

func category(_ u: URL) -> FileCategory {
    let ext = u.pathExtension.lowercased()
    if documentExtensions.contains(ext) { return .document }
    if ffmpegOnlyVideo.contains(ext) { return .video }
    if ffmpegOnlyAudio.contains(ext) { return .audio }
    guard let t = UTType(filenameExtension: ext) else { return .other }
    if t.conforms(to: .pdf) { return .pdf }
    if t.conforms(to: .image) { return .image }
    if t.conforms(to: .movie) || t.conforms(to: .video) { return .video }
    if t.conforms(to: .audio) { return .audio }
    return .other
}

func fileSize(_ u: URL) -> Int64 {
    ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? NSNumber)?.int64Value ?? 0
}

func byteString(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

/// A file next to the original that never overwrites anything.
func sibling(_ u: URL, ext: String, suffix: String = "") -> URL {
    uniqueURL(u.deletingLastPathComponent()
        .appendingPathComponent(u.deletingPathExtension().lastPathComponent + suffix + "." + ext))
}

// MARK: - ffmpeg

/// Path to ffmpeg (Homebrew, MacPorts or /usr/local), or nil if not installed.
func ffmpegPath() -> String? {
    ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
}

struct FFPreset {
    let title: String
    let ext: String
    var suffix = ""
    let args: [String]
}

private let h264 = ["-c:v", "libx264", "-preset", "medium", "-pix_fmt", "yuv420p",
                    "-c:a", "aac", "-b:a", "160k", "-movflags", "+faststart"]

let videoPresets: [FFPreset] = [
    FFPreset(title: "MP4 (H.264)", ext: "mp4", args: h264 + ["-crf", "23"]),
    FFPreset(title: "MP4 720p", ext: "mp4", suffix: "-720p",
             args: h264 + ["-crf", "23", "-vf", "scale=-2:'min(720,ih)'"]),
    FFPreset(title: "Compress Video (MP4, max 1080p)", ext: "mp4", suffix: "-compressed",
             args: h264 + ["-crf", "28", "-vf", "scale=-2:'min(1080,ih)'"]),
    FFPreset(title: "MOV (HEVC)", ext: "mov",
             args: ["-c:v", "libx265", "-crf", "26", "-tag:v", "hvc1", "-c:a", "aac", "-b:a", "160k"]),
    FFPreset(title: "WebM (VP9)", ext: "webm",
             args: ["-c:v", "libvpx-vp9", "-crf", "32", "-b:v", "0", "-row-mt", "1", "-c:a", "libopus", "-b:a", "128k"]),
    FFPreset(title: "MKV (copy streams, lossless)", ext: "mkv", args: ["-map", "0", "-c", "copy"]),
    FFPreset(title: "GIF (480 px, 12 fps)", ext: "gif",
             args: ["-filter_complex", "fps=12,scale=480:-1:flags=lanczos,split[a][b];[a]palettegen[p];[b][p]paletteuse",
                    "-loop", "0"]),
]

let audioPresets: [FFPreset] = [
    FFPreset(title: "MP3", ext: "mp3", args: ["-vn", "-c:a", "libmp3lame", "-q:a", "2"]),
    FFPreset(title: "M4A (AAC)", ext: "m4a", args: ["-vn", "-c:a", "aac", "-b:a", "192k"]),
    FFPreset(title: "FLAC (lossless)", ext: "flac", args: ["-vn", "-c:a", "flac"]),
    FFPreset(title: "WAV", ext: "wav", args: ["-vn", "-c:a", "pcm_s16le"]),
    FFPreset(title: "OGG (Vorbis)", ext: "ogg", args: ["-vn", "-c:a", "libvorbis", "-q:a", "5"]),
    FFPreset(title: "Opus", ext: "opus", args: ["-vn", "-c:a", "libopus", "-b:a", "128k"]),
]

/// Full argument list for one ffmpeg run. `-n` = never overwrite.
func ffmpegArguments(input: URL, output: URL, preset: FFPreset) -> [String] {
    ["-hide_banner", "-loglevel", "error", "-nostdin", "-n", "-i", input.path] + preset.args + [output.path]
}

func runFFmpeg(_ u: URL, _ preset: FFPreset) throws -> URL {
    guard let ff = ffmpegPath() else { throw ConvertError("ffmpeg not found") }
    let out = sibling(u, ext: preset.ext, suffix: preset.suffix)
    let (code, msg) = runProcess(ff, ffmpegArguments(input: u, output: out, preset: preset))
    guard code == 0 else {
        try? FileManager.default.removeItem(at: out)
        let last = msg.split(separator: "\n").last.map(String.init) ?? "ffmpeg failed"
        throw ConvertError(last)
    }
    return out
}

// MARK: - Actions

extension AppModel {

    /// Runs `work` for every file in the background, then reveals the results in Finder.
    func batch(_ label: String, _ files: [URL], _ work: @escaping (URL) throws -> [URL]) {
        status = "\(label) …"
        DispatchQueue.global(qos: .userInitiated).async {
            var outs: [URL] = [], lastError: String?
            for (i, f) in files.enumerated() {
                if files.count > 1 { DispatchQueue.main.async { self.status = "\(label) (\(i + 1)/\(files.count)) …" } }
                do { outs += try work(f) } catch { lastError = error.localizedDescription }
            }
            if !outs.isEmpty { DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting(outs) } }
            if outs.isEmpty {
                self.report("Failed" + (lastError.map { ": \($0)" } ?? ""), close: false)
            } else {
                self.report("Created \(outs.count) file(s)" + (lastError.map { " · Error: \($0)" } ?? ""),
                            close: lastError == nil)
            }
        }
    }

    // MARK: Compress PDF

    func compressPDFs(_ urls: [URL]) {
        let pdfs = urls.filter { category($0) == .pdf }
        guard !pdfs.isEmpty else { report("No PDFs found", close: false); return }
        status = "Compressing PDF …"
        DispatchQueue.global(qos: .userInitiated).async {
            var before: Int64 = 0, after: Int64 = 0, outs: [URL] = []
            for u in pdfs {
                guard let doc = PDFDocument(url: u) else { continue }
                let out = sibling(u, ext: "pdf", suffix: "-small")
                guard let filter = reducePDFFilter() else { break }
                let ok = doc.write(to: out, withOptions: [PDFDocumentWriteOption(rawValue: "QuartzFilter"): filter])
                guard ok else { continue }
                let b = fileSize(u), a = fileSize(out)
                if a >= b { try? FileManager.default.removeItem(at: out); continue }   // no gain
                before += b; after += a; outs.append(out)
            }
            if outs.isEmpty {
                self.report("PDF is already small – nothing to save", close: false)
            } else {
                DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting(outs) }
                let pct = Int((1 - Double(after) / Double(before)) * 100)
                self.report("\(byteString(before)) → \(byteString(after)) (−\(pct) %)")
            }
        }
    }

    // MARK: Convert – menu depends on file type

    func showConvertMenu(_ urls: [URL]) {
        guard let first = urls.first else { return }
        let cat = category(first)
        let files = urls.filter { category($0) == cat }
        let srcExt = first.pathExtension.lowercased()
        let ff = ffmpegPath() != nil
        let menu = NSMenu()
        func add(_ title: String, _ f: @escaping () -> Void) { menu.addItem(MenuAction(title, f)) }
        func addFF(_ presets: [FFPreset], label: String) {
            for p in presets where !(p.ext == srcExt && p.suffix.isEmpty) {
                add(p.title) { self.batch(label, files) { [try runFFmpeg($0, p)] } }
            }
        }
        let ffHint = "Install ffmpeg for more formats (brew install ffmpeg)"

        menu.addItem(disabledItem(files.count < urls.count
                                  ? "Only \(files.count) of \(urls.count) files match" : "Convert to …"))

        switch cat {
        case .image:
            let formats: [(String, UTType, [String])] = [("JPEG", .jpeg, ["jpg", "jpeg"]), ("PNG", .png, ["png"]),
                                                       ("HEIC", .heic, ["heic"]), ("TIFF", .tiff, ["tif", "tiff"])]
            for (name, type, exts) in formats where !exts.contains(srcExt) {
                add(name) { self.batch("Converting", files) { [try convertImage($0, to: type)] } }
            }
            if ff && srcExt != "webp" {
                let webp = FFPreset(title: "WebP", ext: "webp", args: ["-c:v", "libwebp", "-quality", "85"])
                add("WebP") { self.batch("Converting", files) { [try runFFmpeg($0, webp)] } }
            }
            menu.addItem(.separator())
            add(files.count > 1 ? "PDF (all images in one)" : "PDF") {
                self.batch("Creating PDF", [files[0]]) { _ in [try imagesToPDF(files)] }
            }
        case .pdf:
            add("PNG (every page)") { self.batch("Exporting pages", files) { try pdfToImages($0, type: .png) } }
            add("JPEG (every page)") { self.batch("Exporting pages", files) { try pdfToImages($0, type: .jpeg) } }
            add("Text (TXT)") { self.batch("Extracting text", files) { [try pdfToText($0)] } }
            if files.count > 1 {
                menu.addItem(.separator())
                add("Merge PDFs") { self.batch("Merging", [files[0]]) { _ in [try mergePDFs(files)] } }
            }
        case .video:
            if ff {
                add("MP4 – plays everywhere (fast)") { self.batch("Converting video", files) { [try convertToMP4($0)] } }
                addFF(videoPresets.filter { $0.title != "MP4 (H.264)" }, label: "Converting video")
                menu.addItem(.separator())
                menu.addItem(disabledItem("Audio only"))
                addFF(audioPresets.filter { ["mp3", "m4a", "wav"].contains($0.ext) }, label: "Extracting audio")
            } else if ffmpegOnlyVideo.contains(srcExt) {
                menu.addItem(disabledItem(ffHint))
            } else {
                add("MP4 (H.264)") { self.batch("Converting video", files) {
                    [try exportAV($0, preset: AVAssetExportPresetHighestQuality, type: .mp4, ext: "mp4")] } }
                add("MP4 720p") { self.batch("Converting video", files) {
                    [try exportAV($0, preset: AVAssetExportPreset1280x720, type: .mp4, ext: "mp4", suffix: "-720p")] } }
                add("MOV (HEVC)") { self.batch("Converting video", files) {
                    [try exportAV($0, preset: AVAssetExportPresetHEVCHighestQuality, type: .mov, ext: "mov")] } }
                menu.addItem(.separator())
                add("Audio only → M4A") { self.batch("Extracting audio", files) {
                    [try exportAV($0, preset: AVAssetExportPresetAppleM4A, type: .m4a, ext: "m4a")] } }
                menu.addItem(.separator())
                menu.addItem(disabledItem(ffHint))
            }
        case .audio:
            if ff {
                addFF(audioPresets, label: "Converting audio")
            } else if ffmpegOnlyAudio.contains(srcExt) {
                menu.addItem(disabledItem(ffHint))
            } else {
                if srcExt != "m4a" {
                    add("M4A (AAC)") { self.batch("Converting audio", files) {
                        [try exportAV($0, preset: AVAssetExportPresetAppleM4A, type: .m4a, ext: "m4a")] } }
                }
                if srcExt != "wav" {
                    add("WAV") { self.batch("Converting audio", files) {
                        [try afconvert($0, args: ["-f", "WAVE", "-d", "LEI16"], ext: "wav")] } }
                }
                if !["aif", "aiff"].contains(srcExt) {
                    add("AIFF") { self.batch("Converting audio", files) {
                        [try afconvert($0, args: ["-f", "AIFF", "-d", "BEI16"], ext: "aiff")] } }
                }
                menu.addItem(.separator())
                menu.addItem(disabledItem(ffHint))
            }
        case .document:
            let formats = [("Word (DOCX)", "docx"), ("RTF", "rtf"), ("Text (TXT)", "txt"),
                           ("HTML", "html"), ("OpenDocument (ODT)", "odt")]
            for (name, fmt) in formats where fmt != srcExt {
                add(name) { self.batch("Converting", files) { [try textutil($0, to: fmt)] } }
            }
        case .other:
            report("Can't convert this format (yet)", close: false)
            return
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

// MARK: - Converters

/// Quartz filter: images in the PDF become JPEG (quality 0.6), max 2400 px, 150 dpi.
/// Much gentler than Apple's built-in "Reduce File Size" filter.
func reducePDFFilter() -> QuartzFilter? {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Ablage", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("Compress PDF.qfilter")
    let plist: [String: Any] = [
        "Domains": ["Applications": true, "Printing": true],
        "FilterType": 1,
        "Name": "Ablage – Compress PDF",
        "FilterData": ["ColorSettings": ["ImageSettings": [
            "Compression Quality": 0.6,
            "ImageCompression": "ImageJPEGCompress",
            "ImageScaleSettings": [
                "ImageResolution": 150, "ImageScaleFactor": 0.0, "ImageScaleInterpolate": true,
                "ImageSizeMax": 2400, "ImageSizeMin": 0,
            ],
        ]]],
    ]
    guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0),
          (try? data.write(to: url)) != nil else { return nil }
    return QuartzFilter(url: url)
}

func convertImage(_ u: URL, to type: UTType) throws -> URL {
    guard let src = CGImageSourceCreateWithURL(u as CFURL, nil),
          var img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw ConvertError("Can't read image") }
    let out = sibling(u, ext: type.preferredFilenameExtension ?? "img")
    guard let dst = CGImageDestinationCreateWithURL(out as CFURL, type.identifier as CFString, 1, nil) else {
        throw ConvertError("Format not supported")
    }
    // JPEG has no transparency – flatten onto white instead of black.
    if type == .jpeg, img.alphaInfo != .none, img.alphaInfo != .noneSkipLast, img.alphaInfo != .noneSkipFirst,
       let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!,
                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
        let r = CGRect(x: 0, y: 0, width: img.width, height: img.height)
        ctx.setFillColor(.white); ctx.fill(r); ctx.draw(img, in: r)
        if let flat = ctx.makeImage() { img = flat }
    }
    let props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
    var opts = props
    opts[kCGImageDestinationLossyCompressionQuality] = 0.9
    CGImageDestinationAddImage(dst, img, opts as CFDictionary)
    guard CGImageDestinationFinalize(dst) else { throw ConvertError("Saving failed") }
    return out
}

func imagesToPDF(_ urls: [URL]) throws -> URL {
    let doc = PDFDocument()
    for u in urls {
        if let img = NSImage(contentsOf: u), let page = PDFPage(image: img) { doc.insert(page, at: doc.pageCount) }
    }
    guard doc.pageCount > 0 else { throw ConvertError("No readable images") }
    let out = urls.count == 1 ? sibling(urls[0], ext: "pdf")
        : uniqueURL(urls[0].deletingLastPathComponent().appendingPathComponent("Images.pdf"))
    guard doc.write(to: out) else { throw ConvertError("Couldn't save PDF") }
    return out
}

func pdfToImages(_ u: URL, type: UTType) throws -> [URL] {
    guard let doc = PDFDocument(url: u), doc.pageCount > 0 else { throw ConvertError("Can't read PDF") }
    let ext = type.preferredFilenameExtension ?? "png"
    let base = u.deletingPathExtension().lastPathComponent
    let dir: URL
    if doc.pageCount == 1 {
        dir = u.deletingLastPathComponent()
    } else {
        dir = uniqueURL(u.deletingLastPathComponent().appendingPathComponent("\(base) – Pages"))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    let scale: CGFloat = 200.0 / 72.0   // 200 dpi
    var outs: [URL] = []
    for i in 0..<doc.pageCount {
        guard let page = doc.page(at: i) else { continue }
        let b = page.bounds(for: .mediaBox)
        let w = Int(b.width * scale), h = Int(b.height * scale)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { continue }
        ctx.setFillColor(.white); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: ctx)
        guard let img = ctx.makeImage() else { continue }
        let name = doc.pageCount == 1 ? "\(base).\(ext)" : "Page \(i + 1).\(ext)"
        let out = uniqueURL(dir.appendingPathComponent(name))
        guard let dst = CGImageDestinationCreateWithURL(out as CFURL, type.identifier as CFString, 1, nil) else { continue }
        CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        if CGImageDestinationFinalize(dst) { outs.append(out) }
    }
    if outs.isEmpty { throw ConvertError("No page exported") }
    return doc.pageCount == 1 ? outs : [dir]
}

func pdfToText(_ u: URL) throws -> URL {
    guard let doc = PDFDocument(url: u) else { throw ConvertError("Can't read PDF") }
    let text = doc.string ?? ""
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        throw ConvertError("No text in PDF (scanned?)")
    }
    let out = sibling(u, ext: "txt")
    try text.write(to: out, atomically: true, encoding: .utf8)
    return out
}

func mergePDFs(_ urls: [URL]) throws -> URL {
    let merged = PDFDocument()
    for u in urls {
        guard let d = PDFDocument(url: u) else { continue }
        for i in 0..<d.pageCount { if let p = d.page(at: i) { merged.insert(p, at: merged.pageCount) } }
    }
    guard merged.pageCount > 0 else { throw ConvertError("No readable PDFs") }
    let out = uniqueURL(urls[0].deletingLastPathComponent().appendingPathComponent("Merged.pdf"))
    guard merged.write(to: out) else { throw ConvertError("Saving failed") }
    return out
}

/// Fallback without ffmpeg: AVFoundation export.
func exportAV(_ u: URL, preset: String, type: AVFileType, ext: String, suffix: String = "") throws -> URL {
    let asset = AVURLAsset(url: u)
    guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
        throw ConvertError("Export not possible for this file")
    }
    let out = sibling(u, ext: ext, suffix: suffix)
    session.outputURL = out
    session.outputFileType = type
    let done = DispatchSemaphore(value: 0)
    session.exportAsynchronously { done.signal() }
    done.wait()
    guard session.status == .completed else {
        try? FileManager.default.removeItem(at: out)
        throw ConvertError(session.error?.localizedDescription ?? "Export failed")
    }
    return out
}

func afconvert(_ u: URL, args: [String], ext: String) throws -> URL {
    let out = sibling(u, ext: ext)
    let (code, msg) = runProcess("/usr/bin/afconvert", args + [u.path, out.path])
    guard code == 0 else { throw ConvertError(msg.isEmpty ? "afconvert failed" : msg) }
    return out
}

func textutil(_ u: URL, to fmt: String) throws -> URL {
    let out = sibling(u, ext: fmt)
    let (code, msg) = runProcess("/usr/bin/textutil", ["-convert", fmt, "-output", out.path, u.path])
    guard code == 0 else { throw ConvertError(msg.isEmpty ? "textutil failed" : msg) }
    return out
}

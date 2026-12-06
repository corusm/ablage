import AppKit
import Foundation

// MARK: - Video → MP4 that plays everywhere
//
// WebM, MKV, AVI … become H.264/AAC MP4. If the streams already are H.264/HEVC and
// AAC/MP3, they are only repackaged (seconds, no quality loss); otherwise the Mac's
// hardware encoder does the work, with the x264 software encoder as a fallback.

/// Codecs of the first video and audio stream, read with ffprobe.
struct StreamInfo: Equatable {
    var video: String?
    var audio: String?
}

func ffprobePath() -> String? {
    guard let ff = ffmpegPath() else { return nil }
    let probe = (ff as NSString).deletingLastPathComponent + "/ffprobe"
    return FileManager.default.isExecutableFile(atPath: probe) ? probe : nil
}

func probeStreams(_ u: URL) -> StreamInfo? {
    guard let probe = ffprobePath() else { return nil }
    let (code, out) = runProcess(probe, ["-v", "error", "-show_entries", "stream=codec_type,codec_name",
                                         "-of", "csv=p=0", u.path])
    guard code == 0 else { return nil }
    return parseStreams(out)
}

/// Parses ffprobe's "codec_name,codec_type" lines (first video and audio stream win).
func parseStreams(_ csv: String) -> StreamInfo {
    var info = StreamInfo()
    for line in csv.split(separator: "\n") {
        let f = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard f.count >= 2 else { continue }
        if f[1] == "video", info.video == nil, f[0] != "mjpeg", f[0] != "png" { info.video = f[0] }  // skip cover art
        if f[1] == "audio", info.audio == nil { info.audio = f[0] }
    }
    return info
}

/// ffmpeg arguments for an MP4 that plays everywhere. `hardware` picks the
/// VideoToolbox encoder; nil `info` (no ffprobe) always re-encodes.
func mp4Arguments(_ info: StreamInfo?, hardware: Bool) -> [String] {
    let maps = ["-map", "0:v:0", "-map", "0:a:0?", "-sn", "-dn"]
    let audio: [String]
    switch info?.audio {
    case "aac", "mp3", nil where info != nil: audio = ["-c:a", "copy"]
    default: audio = ["-c:a", "aac", "-b:a", "160k"]
    }
    switch info?.video {
    case "h264":
        return maps + ["-c:v", "copy"] + audio + ["-movflags", "+faststart"]
    case "hevc":
        return maps + ["-c:v", "copy", "-tag:v", "hvc1"] + audio + ["-movflags", "+faststart"]
    default:
        let video = hardware
            ? ["-c:v", "h264_videotoolbox", "-q:v", "62", "-allow_sw", "1"]
            : ["-c:v", "libx264", "-preset", "veryfast", "-crf", "22"]
        return maps + video + ["-pix_fmt", "yuv420p"] + audio + ["-movflags", "+faststart"]
    }
}

/// Converts one video to MP4 next to it. Never overwrites anything.
/// Tries: copy the streams (if they fit) → hardware encoder → software encoder.
func convertToMP4(_ u: URL) throws -> URL {
    guard let ff = ffmpegPath() else { throw ConvertError("ffmpeg not found (brew install ffmpeg)") }
    let info = probeStreams(u)
    // Without ffprobe the audio codec is unknown, so re-encode it too.
    let reencode = StreamInfo(video: nil, audio: info == nil ? "unknown" : info?.audio)
    var attempts = [mp4Arguments(reencode, hardware: true), mp4Arguments(reencode, hardware: false)]
    if info?.video == "h264" || info?.video == "hevc" { attempts.insert(mp4Arguments(info, hardware: true), at: 0) }
    let out = sibling(u, ext: "mp4", suffix: u.pathExtension.lowercased() == "mp4" ? "-converted" : "")
    var lastError = "ffmpeg failed"
    for args in attempts {
        let (code, msg) = runProcess(ff, ["-hide_banner", "-loglevel", "error", "-nostdin", "-n", "-i", u.path] + args + [out.path])
        if code == 0 { return out }
        try? FileManager.default.removeItem(at: out)
        lastError = msg.split(separator: "\n").last.map(String.init) ?? lastError
    }
    throw ConvertError(lastError)
}

// MARK: - Automatically convert new videos in a folder

/// Watches a folder (Downloads by default) and turns new WebM/MKV/AVI … into MP4.
final class VideoWatcher {
    static let extensions: Set<String> = ["webm", "mkv", "avi", "flv", "wmv", "mpg", "mpeg", "ogv", "3gp", "ts", "m2ts", "vob", "asf"]

    var onConverted: (_ original: URL, _ mp4: URL) -> Void = { _, _ in }
    var onMessage: (String) -> Void = { _ in }
    var trashOriginals = false

    private var source: DispatchSourceFileSystemObject?
    private var fd: Int32 = -1
    private var folder: URL?
    private var known: Set<String> = []
    private let queue = DispatchQueue(label: "ablage.video-watcher")
    private var pending = false

    func start(_ folder: URL) {
        stop()
        self.folder = folder
        fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { onMessage("Can't watch \(folder.lastPathComponent)"); return }
        // Only files that show up from now on – not everything already in the folder.
        known = Set(videos(in: folder).map(\.path))
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename], queue: queue)
        src.setEventHandler { [weak self] in self?.scheduleScan() }
        src.setCancelHandler { [fd] in close(fd) }
        source = src
        src.resume()
    }

    func stop() {
        source?.cancel()
        source = nil
        fd = -1
    }

    private func videos(in folder: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles])) ?? []
        return items.filter { Self.extensions.contains($0.pathExtension.lowercased()) }
    }

    /// Browsers write to a temporary name and rename at the end; wait a moment and
    /// only take files whose size has stopped changing.
    private func scheduleScan() {
        guard !pending else { return }
        pending = true
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.pending = false
            self.scan()
        }
    }

    private func scan() {
        guard let folder else { return }
        for u in videos(in: folder) where !known.contains(u.path) {
            let size = fileSize(u)
            Thread.sleep(forTimeInterval: 1)
            guard size > 0, size == fileSize(u) else { scheduleScan(); continue }  // still downloading
            known.insert(u.path)
            DispatchQueue.main.async { self.onMessage("Converting \(u.lastPathComponent) to MP4 …") }
            do {
                let mp4 = try convertToMP4(u)
                if trashOriginals { try? FileManager.default.trashItem(at: u, resultingItemURL: nil) }
                known.insert(mp4.path)
                DispatchQueue.main.async { self.onConverted(u, mp4) }
            } catch {
                DispatchQueue.main.async { self.onMessage("\(u.lastPathComponent): \(error.localizedDescription)") }
            }
        }
    }
}

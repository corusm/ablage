import AppKit
import SwiftUI

/// Checks GitHub for a newer release and installs it in place.
///
/// Checks run shortly after launch and then every 6 hours. A newer release shows a
/// prominent banner in the panel; "Install & Restart" downloads Ablage-macOS.zip,
/// checks the bundle, swaps it in after Ablage quits and starts the new version.
final class Updater: ObservableObject {
    struct Release: Equatable {
        let version: String
        let zip: URL
        let page: URL
    }

    enum Phase: Equatable {
        case idle
        case checking
        case installing(String)
        case failed(String)
    }

    static let repo = "corusm/ablage"
    static let asset = "Ablage-macOS.zip"

    @Published var available: Release?
    @Published var phase: Phase = .idle
    @Published var autoInstall: Bool = UserDefaults.standard.bool(forKey: "autoInstallUpdates") {
        didSet {
            UserDefaults.standard.set(autoInstall, forKey: "autoInstallUpdates")
            if autoInstall, available != nil { install() }
        }
    }

    /// Short messages for the panel's status line ("Ablage is up to date").
    var onMessage: (String) -> Void = { _ in }
    /// Called when the banner appears or disappears, so the panel can resize.
    var onChange: () -> Void = {}
    /// Automatic installs only happen while this says it's safe (panel closed, shelf empty),
    /// because restarting empties the shelf. Otherwise the banner waits for a click.
    var canAutoInstall: () -> Bool = { true }

    let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    private var timer: Timer?

    func start() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.check() }
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in self?.check() }
    }

    // MARK: Check

    func check(manual: Bool = false) {
        if case .installing = phase { return }
        phase = .checking
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Ablage/\(current)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        URLSession.shared.dataTask(with: req) { data, _, error in
            let release = data.flatMap(Self.parse)
            DispatchQueue.main.async {
                self.phase = .idle
                guard let release else {
                    if manual { self.onMessage("Couldn't check for updates" + (error.map { ": \($0.localizedDescription)" } ?? "")) }
                    return
                }
                if Self.isNewer(release.version, than: self.current) {
                    let changed = self.available != release
                    self.available = release
                    if changed { self.onChange() }
                    if self.autoInstall && !manual && self.canAutoInstall() { self.install() }
                } else if manual {
                    self.onMessage("Ablage \(self.current) is up to date")
                }
            }
        }.resume()
    }

    static func parse(_ data: Data) -> Release? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let page = (json["html_url"] as? String).flatMap(URL.init(string:)),
              let assets = json["assets"] as? [[String: Any]],
              let zip = assets.first(where: { $0["name"] as? String == asset })?["browser_download_url"] as? String,
              let zipURL = URL(string: zip), zipURL.scheme == "https"
        else { return nil }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        return Release(version: version, zip: zipURL, page: page)
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }, pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: Install

    func install() {
        guard let release = available else { return }
        if case .installing = phase { return }
        let app = Bundle.main.bundleURL
        guard FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path),
              !app.path.contains("/AppTranslocation/") else {
            fail("Can't replace Ablage here – move it to Applications or download the update yourself")
            return
        }
        phase = .installing("Downloading \(release.version)…")
        URLSession.shared.downloadTask(with: release.zip) { tmp, response, error in
            guard let tmp, (response as? HTTPURLResponse)?.statusCode == 200 else {
                DispatchQueue.main.async { self.fail("Download failed" + (error.map { ": \($0.localizedDescription)" } ?? "")) }
                return
            }
            do {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ablage-update-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let zip = dir.appendingPathComponent(Self.asset)
                try FileManager.default.moveItem(at: tmp, to: zip)
                DispatchQueue.main.async { self.phase = .installing("Installing \(release.version)…") }
                let newApp = try Self.unpack(zip, in: dir, expecting: release.version)
                DispatchQueue.main.async { self.relaunch(replacing: app, with: newApp) }
            } catch {
                DispatchQueue.main.async { self.fail((error as? UpdateError)?.message ?? error.localizedDescription) }
            }
        }.resume()
    }

    struct UpdateError: Error { let message: String }

    /// Unzips the download and makes sure it is an intact Ablage of the expected version.
    static func unpack(_ zip: URL, in dir: URL, expecting version: String) throws -> URL {
        let out = dir.appendingPathComponent("unpacked")
        guard runProcess("/usr/bin/ditto", ["-x", "-k", zip.path, out.path]).0 == 0 else {
            throw UpdateError(message: "Couldn't unpack the update")
        }
        let app = out.appendingPathComponent("Ablage.app")
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
              info["CFBundleShortVersionString"] as? String == version else {
            throw UpdateError(message: "The download isn't the expected Ablage version")
        }
        guard runProcess("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]).0 == 0 else {
            throw UpdateError(message: "The downloaded app is damaged")
        }
        return app
    }

    /// Hands over to a small shell script that waits for Ablage to quit, swaps the
    /// bundles (putting the old one back if anything goes wrong) and starts the new one.
    private func relaunch(replacing app: URL, with newApp: URL) {
        let script = """
        pid="$1"; new="$2"; app="$3"; old="$3.old"
        while kill -0 "$pid" 2>/dev/null; do sleep 0.2; done
        rm -rf "$old"
        if mv "$app" "$old"; then
          if mv "$new" "$app"; then rm -rf "$old"; else mv "$old" "$app"; fi
        fi
        xattr -dr com.apple.quarantine "$app" 2>/dev/null
        open "$app"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "sh", String(ProcessInfo.processInfo.processIdentifier), newApp.path, app.path]
        do {
            try p.run()
        } catch {
            fail("Couldn't start the installer: \(error.localizedDescription)")
            return
        }
        NSApp.terminate(nil)
    }

    private func fail(_ message: String) {
        phase = .failed(message)
        onChange()
    }

    func openReleasePage() {
        NSWorkspace.shared.open(available?.page ?? URL(string: "https://github.com/\(Self.repo)/releases/latest")!)
    }
}

/// The eye-catching "update available" banner at the top of the panel.
struct UpdateBanner: View {
    @ObservedObject var updater: Updater

    var body: some View {
        if let release = updater.available {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(.white, Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ablage \(release.version) is available").font(.subheadline.weight(.semibold))
                    Group {
                        switch updater.phase {
                        case .installing(let msg): Text(msg)
                        case .failed(let msg): Text(msg).foregroundStyle(.red)
                        default:
                            HStack(spacing: 6) {
                                Text("You have \(updater.current)")
                                Button("What's new") { updater.openReleasePage() }.buttonStyle(.link).foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 4)
                switch updater.phase {
                case .installing:
                    ProgressView().controlSize(.small)
                case .failed:
                    Button("Download") { updater.openReleasePage() }.buttonStyle(.bordered)
                default:
                    Button("Install & Restart") { updater.install() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(10)
            .background {
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                shape.fill(Color.accentColor.opacity(0.14))
                    .overlay(shape.strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1))
            }
            .help("Release notes: \(release.page.absoluteString)")
        }
    }
}

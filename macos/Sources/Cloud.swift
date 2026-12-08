import AppKit
import Foundation
import Security

// MARK: - Cloud upload add-on
//
// A tile per account: drop files → they're uploaded to an "Ablage" folder and a public
// link lands on the clipboard. Nextcloud / ownCloud (most university "Sync & Share"
// services run on them) via WebDAV + the sharing API, and pCloud via its HTTP API.
// Passwords are never stored: Nextcloud hands out an app password through its browser
// login, pCloud a login token. Both live in the Keychain.

enum CloudKind: String, Codable { case nextcloud, webdav, pcloud }

struct CloudAccount: Codable, Identifiable, Equatable {
    var id = UUID()
    var kind: CloudKind
    /// Nextcloud: base URL (https://cloud.example.org). pCloud: API host (eapi.pcloud.com).
    var server: String
    var user: String
    var name: String
    var folder = "Ablage"

    var tileID: String { "cloud:" + id.uuidString }
    var secret: String? { Keychain.get(id.uuidString) }
}

enum Keychain {
    static let service = "Ablage Cloud"

    static func set(_ secret: String, for account: String) {
        delete(account)
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecValueData as String: Data(secret.utf8),
                                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        SecItemAdd(q as CFDictionary, nil)
    }

    static func get(_ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func delete(_ account: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
    }
}

struct CloudError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

/// Name for a folder holding several uploaded files: "2026-12-06 14.05.09".
func uploadBatchName(_ date: Date = Date()) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH.mm.ss"
    return f.string(from: date)
}

/// Folders can't be uploaded as such – they go up as a zip.
func prepareUploads(_ urls: [URL]) throws -> [URL] {
    try urls.map { u in
        var dir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: u.path, isDirectory: &dir), dir.boolValue else { return u }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("Ablage Upload \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let zip = tmp.appendingPathComponent(u.lastPathComponent + ".zip")
        guard runProcess("/usr/bin/ditto", ["-c", "-k", "--keepParent", u.path, zip.path]).0 == 0 else {
            throw CloudError("Couldn't zip \(u.lastPathComponent)")
        }
        return zip
    }
}

/// No cookies: every request carries its own login, and a server session can't stand in for it.
let cloudSession: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.httpCookieStorage = nil
    c.httpShouldSetCookies = false
    c.urlCache = nil
    return URLSession(configuration: c)
}()

private func basicAuth(_ user: String, _ password: String) -> String {
    "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
}

private func formBody(_ fields: [(String, String)]) -> Data {
    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: "&=+?/")
    return Data(fields.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
        .joined(separator: "&").utf8)
}

private func status(_ r: URLResponse) -> Int { (r as? HTTPURLResponse)?.statusCode ?? 0 }

// MARK: Nextcloud / ownCloud

enum Nextcloud {
    /// "https://cloud.example.org/" or "cloud.example.org" → "https://cloud.example.org"
    static func normalize(_ s: String) -> String? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.contains("://") { t = "https://" + t }
        while t.hasSuffix("/") { t.removeLast() }
        for suffix in ["/index.php", "/remote.php/webdav", "/remote.php/dav"] where t.hasSuffix(suffix) {
            t.removeLast(suffix.count)
        }
        guard let u = URL(string: t), let scheme = u.scheme, ["https", "http"].contains(scheme), u.host != nil else { return nil }
        return t
    }

    /// A WebDAV address as typed, kept as is apart from scheme and trailing slashes.
    static func normalizeDAV(_ s: String) -> String? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.contains("://") { t = "https://" + t }
        if t.hasPrefix("webdavs://") { t = "https://" + t.dropFirst("webdavs://".count) }
        if t.hasPrefix("davs://") { t = "https://" + t.dropFirst("davs://".count) }
        t = trimSlash(t)
        guard let u = URL(string: t), let scheme = u.scheme, ["https", "http"].contains(scheme), u.host != nil else { return nil }
        return t
    }

    static func encodePath(_ path: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: ";?#")
        return path.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
            .joined(separator: "/")
    }

    /// Browser login (Login Flow v2): returns (server, user, app password).
    static func browserLogin(_ server: String, onWaiting: @escaping (URL) -> Void) async throws -> (String, String, String) {
        var req = URLRequest(url: URL(string: server + "/index.php/login/v2")!)
        req.httpMethod = "POST"
        req.setValue("Ablage", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await cloudSession.data(for: req)
        guard status(resp) == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let poll = json["poll"] as? [String: Any], let token = poll["token"] as? String,
              let endpoint = (poll["endpoint"] as? String).flatMap(URL.init(string:)),
              let login = (json["login"] as? String).flatMap(URL.init(string:))
        else { throw CloudError("NO_LOGIN_FLOW") }
        onWaiting(login)
        let deadline = Date().addingTimeInterval(10 * 60)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            var p = URLRequest(url: endpoint)
            p.httpMethod = "POST"
            p.httpBody = formBody([("token", token)])
            p.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            guard let (d, r) = try? await cloudSession.data(for: p), status(r) == 200,
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let user = j["loginName"] as? String, let pass = j["appPassword"] as? String else { continue }
            return ((j["server"] as? String).flatMap(normalize) ?? server, user, pass)
        }
        throw CloudError("Login timed out")
    }

    /// The WebDAV folder files go into: Nextcloud's per-user root, or the address given for plain WebDAV.
    static func davRoot(_ a: CloudAccount) -> String {
        a.kind == .webdav ? trimSlash(a.server) : a.server + "/remote.php/dav/files/" + encodePath(a.user)
    }

    /// Where the sharing API would live: before "/remote.php/" for Nextcloud-style WebDAV
    /// addresses, otherwise the server itself.
    static func shareBase(_ a: CloudAccount) -> String? {
        guard a.kind == .webdav else { return a.server }
        if let r = a.server.range(of: "/remote.php/") { return String(a.server[..<r.lowerBound]) }
        guard let u = URL(string: a.server), let scheme = u.scheme, let host = u.host else { return nil }
        return "\(scheme)://\(host)" + (u.port.map { ":\($0)" } ?? "")
    }

    static func trimSlash(_ s: String) -> String {
        var t = s
        while t.hasSuffix("/") { t.removeLast() }
        return t
    }

    /// Checks user + password with a WebDAV request on `davURL`.
    static func verify(davURL: String, _ user: String, _ password: String) async throws {
        guard let url = URL(string: trimSlash(davURL) + "/") else { throw CloudError("That isn't a valid address") }
        var req = URLRequest(url: url)
        req.httpMethod = "PROPFIND"
        req.setValue("0", forHTTPHeaderField: "Depth")
        req.setValue(basicAuth(user, password), forHTTPHeaderField: "Authorization")
        let (_, resp) = try await cloudSession.data(for: req)
        switch status(resp) {
        case 207: return
        case 401: throw CloudError("Wrong user name or password")
        default: throw CloudError("The server answered \(status(resp)) – is this a WebDAV address?")
        }
    }

    static func verify(_ server: String, _ user: String, _ password: String) async throws {
        try await verify(davURL: server + "/remote.php/dav/files/" + encodePath(user), user, password)
    }

    /// Uploads and returns a link. `isPublic` is false when the server offers no share
    /// links (plain WebDAV): then the link is the file's WebDAV address.
    static func upload(_ files: [URL], to a: CloudAccount, progress: @escaping (String) -> Void) async throws -> (link: String, isPublic: Bool) {
        guard let pass = a.secret else { throw CloudError("Login missing – remove and add the account again") }
        let dav = davRoot(a)
        let auth = basicAuth(a.user, pass)
        func request(_ path: String, _ method: String) -> URLRequest {
            var r = URLRequest(url: URL(string: dav + "/" + encodePath(path) + (path.hasSuffix("/") ? "/" : ""))!)
            r.httpMethod = method
            r.setValue(auth, forHTTPHeaderField: "Authorization")
            return r
        }
        var folder = a.folder
        if files.count > 1 { folder += "/" + uploadBatchName() }
        // Create the folders (405 = already there). The trailing slash matters: some servers
        // redirect "folder" to "folder/", and redirects lose the login.
        var path = ""
        for part in folder.split(separator: "/") {
            path += (path.isEmpty ? "" : "/") + part
            let (_, r) = try await cloudSession.data(for: request(path + "/", "MKCOL"))
            guard [201, 405].contains(status(r)) else {
                throw CloudError(status(r) == 401 ? "Login expired – remove and add the account again"
                                                  : "Couldn't create folder \(path) (\(status(r)))")
            }
        }
        var lastPath = ""
        for (i, f) in files.enumerated() {
            progress(files.count > 1 ? "Uploading \(i + 1) of \(files.count) …" : "Uploading \(f.lastPathComponent) …")
            // Don't overwrite: "name 2.ext" if the name is taken.
            let base = f.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
            var name = f.lastPathComponent.precomposedStringWithCanonicalMapping, n = 2
            while status(try await cloudSession.data(for: request(folder + "/" + name, "HEAD")).1) == 200 {
                name = base + " \(n)" + (f.pathExtension.isEmpty ? "" : "." + f.pathExtension)
                n += 1
            }
            lastPath = folder + "/" + name
            let (_, r) = try await cloudSession.upload(for: request(lastPath, "PUT"), fromFile: f)
            guard [200, 201, 204].contains(status(r)) else { throw CloudError("Upload of \(f.lastPathComponent) failed (\(status(r)))") }
        }
        let shared = files.count > 1 ? folder : lastPath
        progress("Creating link …")
        if let base = shareBase(a), let url = try? await shareLink(base: base, path: "/" + shared, auth: auth) {
            return (url, true)
        }
        if a.kind == .nextcloud {
            throw CloudError("Uploaded, but the server didn't create a link – are public links allowed?")
        }
        return (dav + "/" + encodePath(shared), false)
    }

    /// Public link through the Nextcloud/ownCloud sharing API (OCS).
    static func shareLink(base: String, path: String, auth: String) async throws -> String {
        guard let u = URL(string: base + "/ocs/v2.php/apps/files_sharing/api/v1/shares?format=json") else { throw CloudError("bad URL") }
        var share = URLRequest(url: u)
        share.httpMethod = "POST"
        share.timeoutInterval = 20
        share.setValue(auth, forHTTPHeaderField: "Authorization")
        share.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        share.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        share.httpBody = formBody([("path", path), ("shareType", "3"), ("permissions", "1")])
        let (data, _) = try await cloudSession.data(for: share)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ocs = json["ocs"] as? [String: Any], let d = ocs["data"] as? [String: Any],
              let url = d["url"] as? String else { throw CloudError("no link") }
        return url
    }
}

// MARK: pCloud

enum PCloud {
    static let hosts = ["eapi.pcloud.com", "api.pcloud.com"]  // Europe, United States

    private static func call(_ host: String, _ method: String, _ params: [(String, String)]) async throws -> [String: Any] {
        let base = host.contains("://") ? host : "https://" + host
        var req = URLRequest(url: URL(string: base + "/" + method)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formBody(params)
        let (data, _) = try await cloudSession.data(for: req)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CloudError("pCloud sent an unexpected answer")
        }
        if let code = json["result"] as? Int, code != 0 {
            throw CloudError((json["error"] as? String) ?? "pCloud error \(code)")
        }
        return json
    }

    /// Logs in on the EU or US server; returns (host, token). The password isn't kept.
    static func login(_ email: String, _ password: String, hosts: [String] = hosts) async throws -> (String, String) {
        var lastError: Error = CloudError("Login failed")
        for host in hosts {
            do {
                let j = try await call(host, "userinfo", [("getauth", "1"), ("logout", "1"),
                                                         ("username", email), ("password", password)])
                if let auth = j["auth"] as? String { return (host, auth) }
            } catch { lastError = error }
        }
        throw lastError
    }

    static func upload(_ files: [URL], to a: CloudAccount, progress: @escaping (String) -> Void) async throws -> String {
        guard let auth = a.secret else { throw CloudError("Login missing – remove and add the account again") }
        var folder = "/" + a.folder
        if files.count > 1 { folder += "/" + uploadBatchName() }
        var folderID: Int?
        var path = ""
        for part in folder.split(separator: "/") {
            path += "/" + part
            let j = try await call(a.server, "createfolderifnotexists", [("auth", auth), ("path", path)])
            folderID = (j["metadata"] as? [String: Any])?["folderid"] as? Int
        }
        var lastFileID: Int?
        for (i, f) in files.enumerated() {
            progress(files.count > 1 ? "Uploading \(i + 1) of \(files.count) …" : "Uploading \(f.lastPathComponent) …")
            lastFileID = try await uploadFile(f, folder: path, host: a.server, auth: auth)
        }
        progress("Creating link …")
        let j = files.count > 1
            ? try await call(a.server, "getfolderpublink", [("auth", auth), ("folderid", String(folderID ?? 0))])
            : try await call(a.server, "getfilepublink", [("auth", auth), ("fileid", String(lastFileID ?? 0))])
        guard let link = j["link"] as? String else { throw CloudError("Uploaded, but pCloud didn't create a link") }
        return link
    }

    private static func uploadFile(_ f: URL, folder: String, host: String, auth: String) async throws -> Int {
        let base = host.contains("://") ? host : "https://" + host
        var comps = URLComponents(string: base + "/uploadfile")!
        comps.queryItems = [.init(name: "auth", value: auth), .init(name: "path", value: folder),
                            .init(name: "renameifexists", value: "1"), .init(name: "nopartial", value: "1")]
        let boundary = "AblageBoundary" + UUID().uuidString
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        // Stream the file from disk instead of loading it into memory.
        let body = FileManager.default.temporaryDirectory.appendingPathComponent("ablage-upload-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: body) }
        FileManager.default.createFile(atPath: body.path, contents: nil)
        let out = try FileHandle(forWritingTo: body)
        let name = f.lastPathComponent.precomposedStringWithCanonicalMapping.replacingOccurrences(of: "\"", with: "'")
        out.write(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        let input = try FileHandle(forReadingFrom: f)
        while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty { out.write(chunk) }
        try input.close()
        out.write(Data("\r\n--\(boundary)--\r\n".utf8))
        try out.close()
        let (data, _) = try await cloudSession.upload(for: req, fromFile: body)
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CloudError("Upload failed") }
        if let code = j["result"] as? Int, code != 0 { throw CloudError((j["error"] as? String) ?? "pCloud error \(code)") }
        guard let meta = (j["metadata"] as? [[String: Any]])?.first, let id = meta["fileid"] as? Int else {
            throw CloudError("Upload of \(f.lastPathComponent) failed")
        }
        return id
    }
}

// MARK: - Model glue

extension AppModel {
    func saveCloudAccounts() {
        if let d = try? JSONEncoder().encode(cloudAccounts) { UserDefaults.standard.set(d, forKey: "cloudAccounts") }
    }

    static func loadCloudAccounts() -> [CloudAccount] {
        guard let d = UserDefaults.standard.data(forKey: "cloudAccounts") else { return [] }
        return (try? JSONDecoder().decode([CloudAccount].self, from: d)) ?? []
    }

    func removeCloudAccount(_ a: CloudAccount) {
        Keychain.delete(a.id.uuidString)
        cloudAccounts.removeAll { $0.id == a.id }
        status = "Removed \(a.name)"
    }

    /// Uploads, then puts the link on the clipboard.
    func upload(_ urls: [URL], to a: CloudAccount) {
        status = "Preparing upload …"
        Task {
            do {
                let files = try prepareUploads(urls)
                let progress: (String) -> Void = { msg in DispatchQueue.main.async { self.status = msg } }
                let (link, isPublic) = a.kind == .pcloud
                    ? (try await PCloud.upload(files, to: a, progress: progress), true)
                    : try await Nextcloud.upload(files, to: a, progress: progress)
                await MainActor.run {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link, forType: .string)
                    NSSound(named: "Glass")?.play()
                    self.report(isPublic ? "Link copied: \(link)"
                                         : "Uploaded. This server makes no share links over WebDAV – copied its address instead",
                                close: isPublic)
                }
            } catch {
                await MainActor.run { self.report("Upload failed: \(error.localizedDescription)", close: false) }
            }
        }
    }

    // MARK: Adding accounts

    func addCloudAccount() {
        hidePanelForModal()
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Add a cloud for uploads"
        alert.informativeText = "Files you drop on its tile are uploaded to an “Ablage” folder, and a share link is copied to the clipboard."
        alert.addButton(withTitle: "Nextcloud / ownCloud")
        alert.addButton(withTitle: "WebDAV")
        alert.addButton(withTitle: "pCloud")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: addNextcloud()
        case .alertSecondButtonReturn: addWebDAV()
        case .alertThirdButtonReturn: addPCloud()
        default: break
        }
    }

    private func ask(_ title: String, _ info: String, fields: [(String, Bool)], ok: String) -> [String]? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        var inputs: [NSTextField] = []
        for (placeholder, secure) in fields {
            let f: NSTextField = secure ? NSSecureTextField() : NSTextField()
            f.placeholderString = placeholder
            f.translatesAutoresizingMaskIntoConstraints = false
            f.widthAnchor.constraint(equalToConstant: 300).isActive = true
            stack.addArrangedSubview(f)
            inputs.append(f)
        }
        stack.frame = NSRect(x: 0, y: 0, width: 300, height: CGFloat(fields.count) * 28)
        alert.accessoryView = stack
        alert.addButton(withTitle: ok)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = inputs.first
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return inputs.map { $0.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private func finishAdding(_ a: CloudAccount, secret: String) {
        Keychain.set(secret, for: a.id.uuidString)
        cloudAccounts.append(a)
        report("Added \(a.name) – drop files on its tile to upload them", close: false)
    }

    private func addNextcloud() {
        guard let v = ask("Nextcloud / ownCloud / Sync & Share",
                          "The address you open in the browser, e.g. https://sync.example-university.de",
                          fields: [("https://…", false)], ok: "Continue"),
              let server = Nextcloud.normalize(v[0]) else { return }
        status = "Opening the login page in your browser …"
        Task {
            do {
                let (srv, user, pass) = try await Nextcloud.browserLogin(server) { url in
                    DispatchQueue.main.async {
                        NSWorkspace.shared.open(url)
                        self.status = "Log in in your browser and allow access – Ablage waits …"
                    }
                }
                let host = URL(string: srv)?.host ?? srv
                await MainActor.run {
                    self.finishAdding(CloudAccount(kind: .nextcloud, server: srv, user: user, name: host), secret: pass)
                }
            } catch let e as CloudError where e.message == "NO_LOGIN_FLOW" {
                // ownCloud and older servers: user name + app password (made in the web settings).
                await MainActor.run { self.addNextcloudManually(server) }
            } catch {
                await MainActor.run { self.report("Couldn't add the cloud: \(error.localizedDescription)", close: false) }
            }
        }
    }

    private func addNextcloudManually(_ server: String) {
        NSApp.activate(ignoringOtherApps: true)
        guard let v = ask("Log in to \(URL(string: server)?.host ?? server)",
                          "Create an app password in the web settings (Security → App passwords) and enter it here. It is stored in your Keychain.",
                          fields: [("User name", false), ("App password", true)], ok: "Add"),
              !v[0].isEmpty, !v[1].isEmpty else { return }
        Task {
            do {
                try await Nextcloud.verify(server, v[0], v[1])
                await MainActor.run {
                    self.finishAdding(CloudAccount(kind: .nextcloud, server: server, user: v[0],
                                                   name: URL(string: server)?.host ?? server), secret: v[1])
                }
            } catch {
                await MainActor.run { self.report("Couldn't log in: \(error.localizedDescription)", close: false) }
            }
        }
    }

    /// Any WebDAV server, e.g. university "Sync & Share" services with a WebDAV login.
    private func addWebDAV() {
        guard let v = ask("WebDAV",
                          "The WebDAV address and login your service shows for WebDAV / external apps. The password is stored in your Keychain.",
                          fields: [("https://… (WebDAV address)", false), ("User name", false), ("Password", true)], ok: "Add"),
              let server = Nextcloud.normalizeDAV(v[0]), !v[1].isEmpty, !v[2].isEmpty else { return }
        status = "Checking the login …"
        Task {
            do {
                try await Nextcloud.verify(davURL: server, v[1], v[2])
                await MainActor.run {
                    self.finishAdding(CloudAccount(kind: .webdav, server: server, user: v[1],
                                                   name: URL(string: server)?.host ?? "WebDAV"), secret: v[2])
                }
            } catch {
                await MainActor.run { self.report("Couldn't log in: \(error.localizedDescription)", close: false) }
            }
        }
    }

    private func addPCloud() {
        guard let v = ask("pCloud", "Ablage keeps only a login token in your Keychain, not your password.",
                          fields: [("Email", false), ("Password", true)], ok: "Log In"),
              !v[0].isEmpty, !v[1].isEmpty else { return }
        status = "Logging in to pCloud …"
        Task {
            do {
                let (host, token) = try await PCloud.login(v[0], v[1])
                await MainActor.run {
                    self.finishAdding(CloudAccount(kind: .pcloud, server: host, user: v[0], name: "pCloud"), secret: token)
                }
            } catch {
                await MainActor.run { self.report("pCloud login failed: \(error.localizedDescription)", close: false) }
            }
        }
    }
}

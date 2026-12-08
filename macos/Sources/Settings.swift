import AppKit
import Carbon
import ServiceManagement

// MARK: - Keyboard shortcut

/// The global shortcut that opens Ablage (default ⌃⌥D).
struct Shortcut: Codable, Equatable {
    var keyCode: UInt32
    var carbonModifiers: UInt32
    var display: String

    static let standard = Shortcut(keyCode: UInt32(kVK_ANSI_D), carbonModifiers: UInt32(controlKey | optionKey),
                                   display: "⌃⌥D")

    /// Reads the shortcut from saved settings: nil means "turned off".
    static func load() -> Shortcut? {
        guard let data = UserDefaults.standard.data(forKey: "shortcut") else { return .standard }
        if data.isEmpty { return nil }
        return (try? JSONDecoder().decode(Shortcut.self, from: data)) ?? .standard
    }

    static func save(_ s: Shortcut?) {
        let data = s.flatMap { try? JSONEncoder().encode($0) } ?? Data()
        UserDefaults.standard.set(data, forKey: "shortcut")
    }

    /// Builds a shortcut from a key press. Needs ⌘, ⌃ or ⌥ (⇧ alone would steal normal typing).
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard !flags.intersection([.command, .control, .option]).isEmpty else { return nil }
        var mods: UInt32 = 0
        var symbols = ""
        if flags.contains(.control) { mods |= UInt32(controlKey); symbols += "⌃" }
        if flags.contains(.option) { mods |= UInt32(optionKey); symbols += "⌥" }
        if flags.contains(.shift) { mods |= UInt32(shiftKey); symbols += "⇧" }
        if flags.contains(.command) { mods |= UInt32(cmdKey); symbols += "⌘" }
        self.init(keyCode: UInt32(event.keyCode), carbonModifiers: mods,
                  display: symbols + Shortcut.keyName(event))
    }

    init(keyCode: UInt32, carbonModifiers: UInt32, display: String) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
        self.display = display
    }

    private static let special: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    private static func keyName(_ e: NSEvent) -> String {
        if let s = special[Int(e.keyCode)] { return s }
        // The key's own label on the current keyboard layout, without ⌥/⇧ variants.
        let chars = e.charactersIgnoringModifiers ?? ""
        if let c = chars.first, !c.isWhitespace { return String(c).uppercased() }
        return "Key \(e.keyCode)"
    }
}

/// System-wide hotkey through Carbon's RegisterEventHotKey (works without Accessibility access).
final class HotKey {
    private var ref: EventHotKeyRef?
    nonisolated(unsafe) static var action: (() -> Void)?
    nonisolated(unsafe) private static var installed = false

    init(action: @escaping () -> Void) {
        HotKey.action = action
        guard !HotKey.installed else { return }
        HotKey.installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { HotKey.action?() }
            return noErr
        }, 1, &spec, nil, nil)
    }

    /// Registers the shortcut (nil turns it off). Returns false if another app already uses it.
    @discardableResult
    func set(_ s: Shortcut?) -> Bool {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        guard let s else { return true }
        let status = RegisterEventHotKey(s.keyCode, s.carbonModifiers, EventHotKeyID(signature: OSType(0x41424C47), id: 1),
                                         GetApplicationEventTarget(), 0, &ref)
        return status == noErr
    }
}

// MARK: - Launch at login

enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    /// Turns "open at login" on or off. Returns a message for the status line.
    static func set(_ on: Bool) -> String {
        do {
            if on {
                try SMAppService.mainApp.register()
                if SMAppService.mainApp.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                    return "Allow Ablage in System Settings → Login Items"
                }
                return "Ablage now opens when you log in"
            } else {
                try SMAppService.mainApp.unregister()
                return "Ablage no longer opens at login"
            }
        } catch {
            return "Couldn't change the login item: \(error.localizedDescription)"
        }
    }
}

// MARK: - Main menu

/// Ablage lives in the menu bar and shows no menus of its own, but text fields only
/// get ⌘X/⌘C/⌘V/⌘A through an Edit menu – so there is always a hidden one.
enum MainMenu {
    static func editItem(selectAll: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(), edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        if selectAll { edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a") }
        item.submenu = edit
        return item
    }

    static func appItem() -> NSMenuItem {
        let item = NSMenuItem(), app = NSMenu()
        app.addItem(withTitle: "Quit Ablage", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = app
        return item
    }

    static func installBase() {
        let main = NSMenu()
        main.addItem(appItem())
        main.addItem(editItem())
        NSApp.mainMenu = main
    }
}

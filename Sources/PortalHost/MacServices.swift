import AppKit
import CoreGraphics
import PortalKit

// MARK: - Privacy curtain

/// Blacks out the Mac's real screens while you control it from the phone.
/// The curtain belongs to Portal Host, which is left out of the capture, so
/// the phone still sees everything; it ignores the mouse, so clicks pass through.
@MainActor
enum Curtain {
    private static var windows: [NSWindow] = []
    private static var labels: [NSTextField] = []
    private static var timer: Timer?
    private static var line = 0
    static var isOn: Bool { !windows.isEmpty }

    /// The Mac owner's first name, from their account.
    static var ownerName: String {
        NSFullUserName().split(separator: " ").first.map(String.init) ?? NSUserName()
    }
    static var lines: [String] { ["This Mac is being possessed\nby \(ownerName)"] }

    static func set(_ on: Bool) {
        guard on != isOn else { return }
        InputLock.set(on)
        if !on {
            timer?.invalidate(); timer = nil
            windows.forEach { $0.orderOut(nil) }; windows = []; labels = []
            return
        }
        line = 0
        for screen in NSScreen.screens {
            let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.level = .screenSaver
            w.backgroundColor = .black
            w.isOpaque = true
            w.ignoresMouseEvents = true
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            w.isReleasedWhenClosed = false
            w.contentView?.wantsLayer = true

            let label = NSTextField(labelWithString: lines[0])
            label.alignment = .center
            label.maximumNumberOfLines = 0
            let size = min(72, screen.frame.width / 18)
            label.font = NSFont.systemFont(ofSize: size, weight: .heavy).rounded
            label.textColor = NSColor(calibratedRed: 0.86, green: 0.78, blue: 1, alpha: 1)
            label.wantsLayer = true
            label.translatesAutoresizingMaskIntoConstraints = false
            w.contentView?.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: w.contentView!.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: w.contentView!.centerYAnchor),
                label.widthAnchor.constraint(lessThanOrEqualTo: w.contentView!.widthAnchor, multiplier: 0.9),
            ])
            w.setFrame(screen.frame, display: true)
            w.orderFrontRegardless()
            w.contentView?.layoutSubtreeIfNeeded()

            // Purple magic glow + a slow float, all in Core Animation (no CPU-hungry redraws).
            if let layer = label.layer {
                layer.shadowColor = NSColor.systemPurple.cgColor
                layer.shadowRadius = 22
                layer.shadowOpacity = 0.9
                layer.shadowOffset = .zero
                let float = CABasicAnimation(keyPath: "transform.translation.y")
                float.fromValue = -14; float.toValue = 14
                float.duration = 2.4
                float.autoreverses = true
                float.repeatCount = .infinity
                float.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.add(float, forKey: "float")
                let glow = CABasicAnimation(keyPath: "shadowRadius")
                glow.fromValue = 10; glow.toValue = 34
                glow.duration = 1.7
                glow.autoreverses = true
                glow.repeatCount = .infinity
                layer.add(glow, forKey: "glow")
            }
            windows.append(w)
            labels.append(label)
        }
        guard lines.count > 1 else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { _ in
            MainActor.assumeIsolated { nextLine() }
        }
    }

    private static func nextLine() {
        line = (line + 1) % lines.count
        for label in labels {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.8
            label.layer?.add(fade, forKey: "swap")
            label.stringValue = lines[line]
        }
    }
}

private extension NSFont {
    var rounded: NSFont {
        guard let d = fontDescriptor.withDesign(.rounded) else { return self }
        return NSFont(descriptor: d, size: pointSize) ?? self
    }
}

// MARK: - Quick actions

enum QuickActions {
    // NX_KEYTYPE_* media keys, posted the same way the keyboard's own keys are.
    private static func mediaKey(_ code: Int32) {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = Int((code << 16) | ((down ? 0xa : 0xb) << 8))
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0,
                               windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1)?
                .cgEvent?.postFromPortal()
        }
    }

    private static func keyCombo(_ code: CGKeyCode, _ flags: CGEventFlags) {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.postFromPortal()
        }
    }

    static func run(_ a: QuickAction) {
        switch a {
        case .lock: keyCombo(12, [.maskCommand, .maskControl])          // ⌃⌘Q
        case .sleepDisplay: shell("/usr/bin/pmset", ["displaysleepnow"])
        case .volumeUp: mediaKey(0)
        case .volumeDown: mediaKey(1)
        case .mute: mediaKey(7)
        case .brightnessUp: mediaKey(2)
        case .brightnessDown: mediaKey(3)
        case .playPause: mediaKey(16)
        case .next: mediaKey(17)
        case .previous: mediaKey(18)
        case .missionControl: shell("/usr/bin/open", ["-a", "Mission Control"])
        case .showDesktop: keyCombo(103, .maskSecondaryFn)              // F11, the default Show Desktop key
        case .spotlight: keyCombo(49, .maskCommand)                     // ⌘Space
        // Arrow keys carry the fn and keypad flags, which the system shortcuts expect.
        case .spaceLeft: keyCombo(123, [.maskControl, .maskSecondaryFn, .maskNumericPad])    // ⌃←
        case .spaceRight: keyCombo(124, [.maskControl, .maskSecondaryFn, .maskNumericPad])   // ⌃→
        case .appsLauncher: shell("/usr/bin/open", ["-a", "Apps"])
        case .appWindows: keyCombo(125, [.maskControl, .maskSecondaryFn, .maskNumericPad])   // ⌃↓
        }
    }

    private static func shell(_ tool: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try? p.run()
    }

    // MARK: Apps

    static func appFolders() -> [URL] {
        ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
         NSHomeDirectory() + "/Applications"].map { URL(fileURLWithPath: $0) }
    }

    static func installedApps() -> [String] {
        var names = Set<String>()
        for dir in appFolders() {
            for u in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            where u.pathExtension == "app" {
                names.insert(u.deletingPathExtension().lastPathComponent)
            }
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    static func open(app name: String) {
        let safe = safeFileName(name)
        for dir in appFolders() {
            let u = dir.appendingPathComponent(safe + ".app")
            if FileManager.default.fileExists(atPath: u.path) {
                NSWorkspace.shared.openApplication(at: u, configuration: .init())
                return
            }
        }
    }
}

// MARK: - Files

/// The phone can browse and fetch files inside the Mac user's home folder
/// only, and anything it sends lands in Downloads/From iPhone.
enum MacFiles {
    static let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL
    static var inbox: URL { home.appendingPathComponent("Downloads/From iPhone", isDirectory: true) }

    /// Resolves a phone-supplied relative path, refusing anything outside home.
    static func resolve(_ relative: String) -> URL? {
        let u = home.appendingPathComponent(relative).standardizedFileURL.resolvingSymlinksInPath()
        let h = home.resolvingSymlinksInPath().path
        return (u.path == h || u.path.hasPrefix(h + "/")) ? u : nil
    }

    static func list(_ relative: String) -> [DirEntry] {
        guard let dir = resolve(relative) else { return [] }
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .isHiddenKey, .isPackageKey]
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        return items.compactMap { u in
            let v = try? u.resourceValues(forKeys: Set(keys))
            let isDir = (v?.isDirectory ?? false) && !(v?.isPackage ?? false)
            return DirEntry(name: u.lastPathComponent, isDir: isDir, size: Int64(v?.fileSize ?? 0))
        }
        .sorted { ($0.isDir ? 0 : 1, $0.name.lowercased()) < ($1.isDir ? 0 : 1, $1.name.lowercased()) }
    }

    /// Picks "name", "name 2", "name 3"… so nothing is overwritten.
    static func freshURL(in dir: URL, name: String) -> URL {
        let safe = safeFileName(name)
        let base = (safe as NSString).deletingPathExtension, ext = (safe as NSString).pathExtension
        var u = dir.appendingPathComponent(safe)
        var n = 2
        while FileManager.default.fileExists(atPath: u.path) {
            u = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return u
    }
}

/// Writes incoming chunks straight to disk.
final class IncomingFile {
    let url: URL
    private let handle: FileHandle
    init?(name: String) {
        try? FileManager.default.createDirectory(at: MacFiles.inbox, withIntermediateDirectories: true)
        url = MacFiles.freshURL(in: MacFiles.inbox, name: name)
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let h = try? FileHandle(forWritingTo: url) else { return nil }
        handle = h
    }
    func write(_ d: Data) { try? handle.write(contentsOf: d) }
    func close() { try? handle.close() }
}

// MARK: - Clipboard

/// Watches the Mac clipboard and forwards plain text to the phone.
/// Items password managers mark as concealed or transient are never sent.
@MainActor
final class ClipboardWatcher {
    private var timer: Timer?
    private var lastCount = NSPasteboard.general.changeCount
    var onChange: (String) -> Void = { _ in }

    func start() {
        lastCount = NSPasteboard.general.changeCount
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    private func poll() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastCount else { return }
        lastCount = pb.changeCount
        let secret: Set<String> = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "com.agilebits.onepassword"]
        if pb.types?.contains(where: { secret.contains($0.rawValue) }) == true { return }
        guard let s = pb.string(forType: .string), !s.isEmpty, s.utf8.count < 1_000_000 else { return }
        onChange(s)
    }

    /// Text from the phone. Recorded so it isn't echoed straight back.
    func set(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
        lastCount = pb.changeCount
    }
}

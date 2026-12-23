// PoE2Pad: a menu bar app for native controller support in Path of Exile 2 on macOS.
// Shows the detected controller and the current mode in the game (gamepadMode, written by the library in the game),
// sets the mode at game start (startGamepad, read by the library once), the button icon type (glyphType:
// 0 auto, 1 Xbox, 2 PlayStation) and the cursor in controller mode (cursorMode: 0 hidden, 1 hidden when the mouse
// is idle, 2 shown). Installs the library (bundled in Resources) into the game and removes it.

import AppKit
import IOKit.hid
import GameController
import UniformTypeIdentifiers

// Menu bar icon. Mouse mode shows the same glyph dimmed. When an action is needed, the badge (an SF Symbol name) is
// shown in a circle to the right of the wings. A template image: the system supplies the color.
func barIcon(gamepad on: Bool, badge: String? = nil) -> NSImage {
    let w: CGFloat = 30, h: CGFloat = 18, mx: CGFloat = 15, k: CGFloat = 0.82, cy: CGFloat = 8.2
    func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: mx + (x - 9) * k, y: cy + (y - 8) * k) }  // gamepad coordinates
    func poly(_ pts: [NSPoint]) -> NSBezierPath {
        let b = NSBezierPath(); b.move(to: pts[0]); for q in pts.dropFirst() { b.line(to: q) }; b.close(); return b
    }
    let full = NSImage(size: NSSize(width: w, height: h), flipped: false) { _ in
        NSColor.black.set()
        // Wings: three blades per side, the right side mirrored.
        let blades: [[(CGFloat, CGFloat)]] = [
            [(9.4, 12.3), (9.4, 10.8), (2.6, 13.3), (0.6, 15.6)],
            [(9.4, 9.9), (9.4, 8.4), (3.8, 10.5), (1.9, 12.6)],
            [(9.4, 7.5), (9.4, 6.0), (5.2, 7.6), (3.4, 9.6)],
        ]
        for mirror in [false, true] {
            for b in blades { poly(b.map { NSPoint(x: mirror ? w - $0.0 : $0.0, y: $0.1) }).fill() }
        }
        // Gamepad body.
        let body = NSBezierPath()
        body.move(to: p(5.5, 12.5)); body.line(to: p(12.5, 12.5))
        body.curve(to: p(17, 4.5), controlPoint1: p(15.5, 12.5), controlPoint2: p(17.5, 7.5))
        body.curve(to: p(12.5, 6.5), controlPoint1: p(16.6, 2.8), controlPoint2: p(14, 4.5))
        body.line(to: p(5.5, 6.5))
        body.curve(to: p(1, 4.5), controlPoint1: p(4, 4.5), controlPoint2: p(1.4, 2.8))
        body.curve(to: p(5.5, 12.5), controlPoint1: p(0.5, 7.5), controlPoint2: p(2.5, 12.5))
        body.close(); body.lineJoinStyle = .round
        // Gap between the wings and the body, then the body with the "II" cut out.
        NSGraphicsContext.current?.compositingOperation = .clear
        body.lineWidth = 3.2; body.stroke()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        body.lineWidth = 1.2; body.fill(); body.stroke()
        NSGraphicsContext.current?.compositingOperation = .clear
        poly([p(6.4, 11.8), p(8.4, 11.8), p(7.9, 6.8), p(6.9, 6.8)]).fill()
        poly([p(9.6, 11.8), p(11.6, 11.8), p(11.1, 6.8), p(10.1, 6.8)]).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        return true
    }
    let img = NSImage(size: NSSize(width: badge == nil ? w : w + 9, height: h), flipped: false) { _ in
        full.draw(in: NSRect(x: 0, y: 0, width: w, height: h), from: .zero, operation: .sourceOver, fraction: on ? 1 : 0.35)
        if let badge, let sym = NSImage(systemSymbolName: badge, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 6.2, weight: .black)) {
            let c = NSPoint(x: w + 4.4, y: 12.4), r: CGFloat = 4.4, s = sym.size
            NSColor.black.setFill()
            NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)).fill()
            sym.draw(in: NSRect(x: c.x - s.width / 2, y: c.y - s.height / 2, width: s.width, height: s.height), from: .zero,
                     operation: .destinationOut, fraction: 1)
        }
        return true
    }
    img.isTemplate = true
    return img
}

// ---------- Languages ----------
// UI strings are English and double as translation keys. Translations are in Resources/<code>.lproj/Localizable.strings
// (lang/ in the repository). The language is the one chosen in the menu (the "language" preference), otherwise the
// system's; without a translation the string stays English. Applies at once, no restart.
var langBundle = Bundle.main
func setLanguage(_ code: String?) {
    langBundle = code.flatMap { Bundle.main.path(forResource: $0, ofType: "lproj") }.flatMap { Bundle(path: $0) } ?? .main
}
func L(_ s: String) -> String { langBundle.localizedString(forKey: s, value: s, table: nil) }

// ---------- Update check ----------
// As in YaMuPlus: releases/latest redirects to the page of the latest release, releases/tag/v1.2.3. The GitHub API
// would give the same, but it allows 60 requests an hour per IP address, which users behind a shared VPN address run
// out of.
let releasesLatest = URL(string: "https://github.com/coperius/PoE2Pad/releases/latest")!
let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
enum Update { case idle, checking, latest, failed(String), available(version: String, page: URL) }
func isNewer(_ a: String, than b: String) -> Bool {
    let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
    for i in 0..<max(x.count, y.count) where (i < x.count ? x[i] : 0) != (i < y.count ? y[i] : 0) {
        return (i < x.count ? x[i] : 0) > (i < y.count ? y[i] : 0)
    }
    return false
}
final class NoRedirect: NSObject, URLSessionTaskDelegate {  // the redirect itself is the answer
    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse,
                    newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

// ---------- Menu items that keep the menu open ----------
// A regular menu item closes the menu when chosen; an item with a view gets the click itself, so the menu stays open.
// Items that change something in place (toggles, choices, installation, the update check) use it; items that open a
// window or another app stay regular. The view shows its item's title, state and enabled state, plus a note under the
// title, and looks like a regular item: the system selection material when highlighted, the menu font, the checkmark
// column (kept in the menu by keepStateColumn), the metrics of macOS 26 menus.
final class StayOpenItemView: NSView {
    let title = NSTextField(labelWithString: ""), noteField = NSTextField(wrappingLabelWithString: "")
    let check = NSImageView(image: NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)!
        .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))!)
    let selection = NSVisualEffectView()
    weak var item: NSMenuItem?
    var note: String?, noteLine: CGFloat = 0  // the height of one line of the note
    // a longer note wraps, as a regular item's subtitle does
    static let inset: CGFloat = 28, rowHeight: CGFloat = 24, noteRow: CGFloat = 12, noteWidth: CGFloat = 300
    init(_ it: NSMenuItem) {
        item = it
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: Self.rowHeight))
        selection.material = .selection
        selection.state = .active
        selection.isEmphasized = true
        selection.wantsLayer = true
        selection.layer?.cornerRadius = 6
        selection.isHidden = true
        addSubview(selection)
        title.font = .menuFont(ofSize: 0)
        noteField.font = .menuFont(ofSize: NSFont.smallSystemFontSize)
        noteField.isSelectable = false  // the click goes to the item
        for v in [check, title, noteField] as [NSView] { addSubview(v) }
        autoresizingMask = .width
        it.view = self
    }
    required init?(coder: NSCoder) { fatalError() }
    var enabled: Bool { (item?.isEnabled ?? false) && item?.action != nil }
    // After the item's title, state, action or note changed: the size follows, also while the menu is open.
    func sync() {
        guard let it = item else { return }
        title.stringValue = it.title
        noteField.stringValue = note ?? ""
        noteField.isHidden = note == nil
        title.sizeToFit()
        let cell = noteField.cell!, big = CGFloat.greatestFiniteMagnitude
        noteLine = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: big, height: big)).height
        noteField.setFrameSize(cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: Self.noteWidth, height: big)))
        let w = Self.inset + max(title.frame.width, note == nil ? 0 : noteField.frame.width) + 24
        // with a note: 6 pt more below it, so that it does not touch the next separator
        let size = NSSize(width: w, height: note == nil ? Self.rowHeight
                          : Self.rowHeight + Self.noteRow + 6 + noteField.frame.height - noteLine)
        needsLayout = true
        needsDisplay = true
        // The menu widens the view to its own width, so only a wider text or a new height is a change.
        if size.height != frame.height || size.width > frame.width {
            setFrameSize(NSSize(width: max(size.width, frame.width), height: size.height))
            // An open status item menu takes a new height only from a re-added item (after the current event).
            onMain { [weak it] in
                guard let it, let m = it.menu else { return }
                let i = m.index(of: it)
                m.removeItem(at: i)
                m.insertItem(it, at: i)
            }
        }
    }
    override func layout() {
        selection.frame = bounds.insetBy(dx: 5, dy: 0)
        // centers: the title 12 pt from the top, the note's first line 14 pt below it, as a regular item's subtitle
        title.setFrameOrigin(NSPoint(x: Self.inset, y: bounds.height - 12 - title.frame.height / 2))
        noteField.setFrameOrigin(NSPoint(x: Self.inset, y: bounds.height - 26 + noteLine / 2 - noteField.frame.height))
        check.sizeToFit()
        check.setFrameOrigin(NSPoint(x: 16 - check.frame.width / 2, y: bounds.height - 12 - check.frame.height / 2))
    }
    override func draw(_ r: NSRect) {
        let on = (item?.isHighlighted ?? false) && enabled
        let text: NSColor = on ? .selectedMenuItemTextColor : enabled ? .labelColor : .tertiaryLabelColor
        selection.isHidden = !on
        title.textColor = text
        noteField.textColor = on ? .selectedMenuItemTextColor : .secondaryLabelColor
        check.contentTintColor = text
        check.isHidden = item?.state != .on
    }
    override func mouseUp(with e: NSEvent) {
        guard enabled, let it = item, let a = it.action else { return }
        NSApp.sendAction(a, to: it.target, from: it)
    }
}
// The checkmark column appears only if a regular item has a state: a blank state image as wide as the checkmark keeps
// it for the items above, which draw their checkmarks themselves.
func keepStateColumn(_ it: NSMenuItem) {
    it.mixedStateImage = NSImage(size: NSSize(width: 13, height: 1))
    it.state = .mixed
}
// Runs a block on the main thread also while a menu is open: the main dispatch queue is not served while the status
// item's menu tracks the mouse, the main run loop in its common modes is.
func onMain(_ block: @escaping () -> Void) {
    RunLoop.main.perform(inModes: [.common], block: block)
    CFRunLoopWakeUp(CFRunLoopGetMain())
}

// ---------- Installing the library into the game ----------
// The game loads libsteam_api.dylib from its Frameworks folder. The PoE2Pad library takes its place; the real one
// moves, unmodified, to steam_api_orig/libsteam_api.dylib (its signature is kept) and receives all Steam calls
// through a re-export. It keeps its file name: in a hardened process dyld loads a library only under the file name
// recorded in its install name. The PoE2Pad library is told from the real one by the string local.poe2pad inside it.
enum GameState { case noGame, original, current, outdated }

struct PadError: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

// A copy on a disk that is not connected is offline: it stays in the lists. A copy is gone when its disk is connected
// and the app is not there.
enum Presence { case here, offline, gone }

// Game copies. The game runs from a Steam copy (started through Steam) or from the copy that the pathofexile2.com version
// keeps in its data folder: started from elsewhere, it restarts into that copy. So the list holds the copies found in
// these places, the copies added by hand or by switching to the running game (gameApps), the copies PoE2Pad is kept in
// (installedApps: a game update puts the original library back) and the current copy (currentGame), all by path.
// Install, Remove and the game status act on the current copy.
enum Game {
    static let fm = FileManager.default
    static let ours = Bundle.main.url(forResource: "libsteam_api", withExtension: "dylib")
    static let id = "com.GGG.PathOfExile2"
    // POE2PAD_GAME_DIR is the Frameworks folder of the only copy, to test installation on a copy; the lists of that
    // test are kept apart from the real ones.
    static let testDir = ProcessInfo.processInfo.environment["POE2PAD_GAME_DIR"]
    static let d = testDir == nil ? UserDefaults.standard : UserDefaults(suiteName: "local.poe2pad.test")!

    static func frameworks(_ app: URL) -> URL { testDir == nil ? app.appendingPathComponent("Contents/Frameworks") : app }
    // Only an app that has libsteam_api.dylib can load the library.
    static func supported(_ app: URL) -> Bool { fm.fileExists(atPath: app.appendingPathComponent("Contents/Frameworks/libsteam_api.dylib").path) }

    // The Steam game folder in the main library and in the extra ones from libraryfolders.vdf, then the data folder of
    // the pathofexile2.com version.
    static var found: [URL] {
        if let t = testDir { return [URL(fileURLWithPath: t)] }
        let home = fm.homeDirectoryForCurrentUser
        let steam = home.appendingPathComponent("Library/Application Support/Steam")
        var roots = [steam.path]
        if let vdf = try? String(contentsOf: steam.appendingPathComponent("steamapps/libraryfolders.vdf"), encoding: .utf8) {
            for line in vdf.split(separator: "\n") {
                let f = line.components(separatedBy: "\"")  // \t\t"path"\t\t"/Volumes/…"
                if f.count >= 4 && f[1] == "path" { roots.append(f[3]) }
            }
        }
        var apps = [URL]()
        for app in roots.map({ URL(fileURLWithPath: $0).appendingPathComponent("steamapps/common/Path of Exile 2/PathOfExileClient.app") })
            + [home.appendingPathComponent("Library/Application Support/Path of Exile 2/Path of Exile 2.app")]
        where supported(app) && !apps.contains(app) { apps.append(app) }  // the main library is in libraryfolders.vdf too
        return apps
    }

    static var gameApps: [String] { get { d.stringArray(forKey: "gameApps") ?? [] } set { d.set(newValue, forKey: "gameApps") } }
    static var installedApps: [String] { get { d.stringArray(forKey: "installedApps") ?? [] } set { d.set(newValue, forKey: "installedApps") } }
    static var currentGame: String? { get { d.string(forKey: "currentGame") } set { d.set(newValue, forKey: "currentGame") } }

    // The chosen copy; until one is chosen, the running one, else the first found.
    static var current: URL? {
        if testDir == nil, let p = currentGame { return URL(fileURLWithPath: p) }
        return running?.app ?? found.first
    }
    static var copies: [URL] {
        var paths = found.map(\.path)
        for p in gameApps + installedApps + [current?.path].compactMap({ $0 }) where !paths.contains(p) { paths.append(p) }
        return paths.map { URL(fileURLWithPath: $0) }
    }
    static func keep(_ app: URL, _ on: Bool) {
        installedApps.removeAll { $0 == app.path }
        if on { installedApps.append(app.path) }
    }
    static func forget(_ path: String) {
        gameApps.removeAll { $0 == path }
        installedApps.removeAll { $0 == path }
        if currentGame == path { currentGame = nil }
    }
    static func presence(_ app: URL) -> Presence {
        if fm.fileExists(atPath: app.path) { return .here }
        let c = app.pathComponents  // "/", "Volumes", name, …
        return c.count > 2 && c[1] == "Volumes" && !fm.fileExists(atPath: "/Volumes/" + c[2]) ? .offline : .gone
    }
    static func volume(_ app: URL) -> String { app.pathComponents.count > 2 ? app.pathComponents[2] : "" }
    // The game version and build from its executable (Info.plist has 1.0 as the version): the strings " tags/1.0.0cc" and
    // " 334594" stand next to each other in __TEXT,__cstring, as the game joins them for its crash reports. Only the
    // Mach-O header and that section (about 260 KB of 84 MB) are read, each time: a game update changes them.
    // shortcut: a thin 64-bit executable only (the Steam and the site copies are arm64 only); a universal one gives nil.
    static func version(_ app: URL) -> (version: String, build: String)? {
        guard let exe = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleExecutable"] as? String,
              let f = try? FileHandle(forReadingFrom: app.appendingPathComponent("Contents/MacOS/" + exe)) else { return nil }
        defer { try? f.close() }
        func read(_ at: Int, _ n: Int) -> Data? { (try? f.seek(toOffset: UInt64(at))).flatMap { _ in try? f.read(upToCount: n) } }
        func u32(_ d: Data, _ o: Int) -> Int { Int(d.subdata(in: o..<o + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }) }
        func name(_ d: Data, _ o: Int) -> String { String(decoding: d.subdata(in: o..<o + 16).prefix { $0 != 0 }, as: UTF8.self) }
        guard let h = read(0, 32), h.count == 32, u32(h, 0) == 0xfeedfacf, let cmds = read(32, u32(h, 20)) else { return nil }
        var o = 0, sec: Data?
        for _ in 0..<u32(h, 16) where sec == nil && o + 8 <= cmds.count {
            if u32(cmds, o) == 0x19 {  // LC_SEGMENT_64: its sections follow, 80 bytes each
                for s in stride(from: o + 72, to: min(o + 72 + u32(cmds, o + 64) * 80, cmds.count - 79), by: 80)
                where name(cmds, s) == "__cstring" && name(cmds, s + 16) == "__TEXT" {
                    sec = read(u32(cmds, s + 48), u32(cmds, s + 40))  // offset, size (the low half of the 64-bit size)
                }
            }
            o += u32(cmds, o + 4)
        }
        guard let sec else { return nil }
        let tag = Data("\0 tags/".utf8)
        var from = sec.startIndex
        while let r = sec.range(of: tag, in: from..<sec.endIndex) {
            from = r.upperBound
            let p = sec[r.upperBound...].split(separator: 0, maxSplits: 2, omittingEmptySubsequences: false)
            guard p.count == 3 else { break }
            let v = String(decoding: p[0], as: UTF8.self), b = String(decoding: p[1], as: UTF8.self).dropFirst()
            if p[1].first == 0x20, !b.isEmpty, b.allSatisfy({ $0.isASCII && $0.isNumber }) { return (v, String(b)) }
        }
        return nil
    }
    // At start: the copies deleted since leave the lists without a message.
    static func prune() {
        for p in Set(gameApps + installedApps + [currentGame].compactMap { $0 }) where presence(URL(fileURLWithPath: p)) == .gone { forget(p) }
    }
    // PoE2Pad 0.1.2 kept one copy: gameApp (chosen by hand; otherwise the first copy found) and installed (PoE2Pad kept in it).
    static func migrate() {
        guard d.object(forKey: "gameApp") != nil || d.object(forKey: "installed") != nil else { return }
        let installed = d.bool(forKey: "installed")
        if let p = d.string(forKey: "gameApp") ?? (installed ? found.first?.path : nil) {
            if !found.map(\.path).contains(p) { gameApps.append(p) }
            currentGame = p
            if installed { installedApps.append(p) }
        }
        d.removeObject(forKey: "gameApp")
        d.removeObject(forKey: "installed")
    }

    // The running game, once it has run for 10 s, and not a temporary copy (the pathofexile2.com updater).
    // shortcut: 10 s is a guess at how long a copy that only starts the game runs before the restart, not measured;
    // measure it if such a copy shows up in the menu.
    static var running: (app: URL, pid: pid_t)? {
        for a in NSRunningApplication.runningApplications(withBundleIdentifier: id) {
            guard let u = a.bundleURL, !u.path.hasPrefix("/private/var/folders/"), !u.path.hasPrefix("/var/folders/"),
                  Date().timeIntervalSince(a.launchDate ?? .distantPast) >= 10 else { continue }
            return (URL(fileURLWithPath: u.path), a.processIdentifier)
        }
        return nil
    }
    // Written by the library at game start: the game's pid and whether its hooks are installed (1 or 0). A file in a
    // copy can be PoE2Pad's while the running game has the original library loaded.
    static var loaded: (pid: pid_t, hooked: Bool)? {
        let url = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/PoE2Pad/loaded")
        guard let f = try? String(contentsOf: url, encoding: .utf8).split(separator: "\n"), f.count == 2, let pid = pid_t(f[0]) else { return nil }
        return (pid, f[1] == "1")
    }

    static var notFound: PadError { PadError(L("Path of Exile 2 was not found. Add it in the PoE2Pad menu: “Game Copy → Add Game Copy…”.")) }

    static func state(_ app: URL) -> GameState {
        guard let cur = try? Data(contentsOf: frameworks(app).appendingPathComponent("libsteam_api.dylib")) else { return .noGame }
        guard cur.range(of: Data("local.poe2pad".utf8)) != nil else { return .original }
        return ours.flatMap { try? Data(contentsOf: $0) } == cur ? .current : .outdated
    }

    // Through a temporary file and a rename: a running game keeps the old copy mapped. The quarantine attribute is
    // removed, otherwise macOS may refuse to let the game load the library.
    static func put(_ src: URL, _ dst: URL) throws {
        let tmp = dst.deletingLastPathComponent().appendingPathComponent("." + dst.lastPathComponent + ".new")
        try? fm.removeItem(at: tmp)
        try fm.copyItem(at: src, to: tmp)
        removexattr(tmp.path, "com.apple.quarantine", 0)
        if rename(tmp.path, dst.path) != 0 {
            let e = errno
            try? fm.removeItem(at: tmp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(e))
        }
    }

    static func install(_ app: URL) throws {
        let fw = frameworks(app)
        guard let ours else { throw PadError(L("The app has no library for the game: the build is incomplete.")) }
                let lib = fw.appendingPathComponent("libsteam_api.dylib"), orig = original(fw)
        if state(app) == .original {
            try fm.createDirectory(at: orig.deletingLastPathComponent(), withIntermediateDirectories: true)
            try put(lib, orig)
        }
        else if !fm.fileExists(atPath: orig.path) { throw restoreHint }  // the game does not start without the real library
        try put(ours, lib)
    }

    static func uninstall(_ app: URL) throws {
        let fw = frameworks(app)
        if state(app) == .original { return }
                let orig = original(fw)
        guard fm.fileExists(atPath: orig.path) else { throw restoreHint }
        try put(orig, fw.appendingPathComponent("libsteam_api.dylib"))
        try fm.removeItem(at: orig.deletingLastPathComponent())
    }

    static func original(_ fw: URL) -> URL { fw.appendingPathComponent("steam_api_orig/libsteam_api.dylib") }

    static var restoreHint: PadError { PadError(L("There is no original Steam API library (steam_api_orig/libsteam_api.dylib) next to the game. Download the game app again "
        + "from pathofexile2.com, or in Steam choose “Properties → Installed Files → Verify integrity of game files”.")) }
}

final class Pad: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var item: NSStatusItem!

    // HID fallback detection: after sleep the controller reconnects over Bluetooth and GameController sometimes
    // never reports it, while the HID device is visible.
    var hidName: String?
    var hidIsXbox = false
    var hidMgr: IOHIDManager?
    // Controller rows at the top of the menu, one per connected controller: the type icon (PlayStation, Xbox, otherwise
    // a generic controller: macOS has no Nintendo symbol) and bold name; below it (macOS 14.4 and later) the type and
    // battery. With none connected, one row with a hint. The items are enabled so that they
    // are not greyed out; clicking one opens the macOS controller settings. Rows are added and removed in place.
    func updatePadItems() {
        let gcs = GCController.controllers()
        // While the game runs, the library writes the model of each player's controller ("players"); the rows of those
        // models get "Player 1" / "Player 2". shortcut: matched by model, two controllers of one model may get each other's
        // label.
        var free = liveMode != nil ? players : []
        func playerLabel(_ model: String) -> String? {
            guard let k = free.firstIndex(of: model) else { return nil }
            free[k] = ""
            return String(format: L("Player %d"), k + 1)
        }
        var rows: [(name: String, info: [String], icon: String)] = gcs.map { c in
            let name = c.vendorName ?? c.productCategory
            var info = [String]()
            if c.productCategory != name { info.append(c.productCategory) }
            if let p = playerLabel(c.productCategory) { info.append(p) }
            if let b = c.battery, b.batteryState != .unknown {
                let pct = Int((b.batteryLevel * 100).rounded())
                info.append(String(format: L(b.batteryState == .charging ? "charging, %d%%" : "battery %d%%"), pct))
            }
            let pc = c.productCategory
            let icon = pc.contains("DualSense") || pc.contains("DualShock") ? "logo.playstation" : pc.contains("Xbox") ? "logo.xbox" : "gamecontroller.fill"
            return (name, info, icon)
        }
        // Pro Controller or Xbox Wireless Controller read over HID when GameController does not report it.
        if let h = hidName {
            if hidIsXbox && !gcs.contains(where: { $0.productCategory.contains("Xbox") }) {
                rows.append((h, [L("read directly over HID")] + [playerLabel("Xbox Wireless Controller")].compactMap { $0 }, "logo.xbox"))
            } else if !hidIsXbox && !gcs.contains(where: { $0.productCategory.contains("Pro Controller") }) {
                rows.append((h, [L("read directly over HID")] + [playerLabel("Switch Pro Controller")].compactMap { $0 }, "gamecontroller.fill"))
            }
        }
        padCount = rows.count
        if rows.isEmpty { rows = [(L("Controller not found"), [L("Connect a controller via Bluetooth or USB")], "gamecontroller")] }
        guard let m = item.menu else { return }
        while padItems.count < rows.count {
            let it = NSMenuItem(title: "", action: #selector(openControllerSettings), keyEquivalent: "")
            it.target = self
            m.insertItem(it, at: padItems.count)
            padItems.append(it)
        }
        while padItems.count > rows.count { m.removeItem(padItems.removeLast()) }
        let font = NSFont.menuFont(ofSize: 0)
        let cfg = NSImage.SymbolConfiguration(pointSize: font.pointSize + 2, weight: .medium)
        for (it, r) in zip(padItems, rows) {
            // Reassigning the title of a row while the menu is open hides its subtitle until the row is hovered.
            let key = ([r.icon, r.name] + r.info).joined(separator: "\n")
            if it.representedObject as? String == key { continue }
            it.representedObject = key
            // macOS 27 does not draw menu item images: the icon goes into the title as an attachment, centered in a
            // cell of one width so that the names line up. A template image is not tinted inside text, so the cell is
            // painted with the label color when drawn (light or dark menu).
            let title = NSMutableAttributedString()
            if let img = NSImage(systemSymbolName: r.icon, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
                let w: CGFloat = 22, s = img.size
                let cell = NSImage(size: NSSize(width: w, height: s.height), flipped: false) { rect in
                    img.draw(in: NSRect(x: (w - s.width) / 2, y: 0, width: s.width, height: s.height))
                    NSColor.labelColor.set()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                let a = NSTextAttachment()
                a.image = cell
                a.bounds = NSRect(x: 0, y: font.descender + 1, width: w, height: s.height)
                title.append(NSAttributedString(attachment: a))
                title.append(NSAttributedString(string: " "))
            }
            title.append(NSAttributedString(string: r.name, attributes: [.font: NSFont.systemFont(ofSize: font.pointSize, weight: .semibold)]))
            it.attributedTitle = title
            if #available(macOS 14.4, *) { it.subtitle = r.info.joined(separator: " · ") }
        }
    }
    @objc func openControllerSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Game-Controller-Settings.extension")!)
    }
    func setupHID() {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Any]] = [
            [kIOHIDVendorIDKey: 0x057E, kIOHIDProductIDKey: 0x2009],
            [kIOHIDVendorIDKey: 0x045E, kIOHIDProductIDKey: 0x0B4F, kIOHIDDeviceUsagePageKey: 0x01, kIOHIDDeviceUsageKey: 0x05]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(m, matches as CFArray)
        let me = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(m, { ctx, _, _, dev in
            let s = Unmanaged<Pad>.fromOpaque(ctx!).takeUnretainedValue()
            let vid = (IOHIDDeviceGetProperty(dev, kIOHIDVendorIDKey as CFString) as? Int) ?? 0
            s.hidIsXbox = (vid == 0x045E)
            s.hidName = (IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String)
                ?? (s.hidIsXbox ? "Xbox Wireless Controller" : "Pro Controller")
            s.updateMenu()
        }, me)
        IOHIDManagerRegisterDeviceRemovalCallback(m, { ctx, _, _, _ in
            let s = Unmanaged<Pad>.fromOpaque(ctx!).takeUnretainedValue()
            s.hidName = nil
            s.hidIsXbox = false
            s.updateMenu()
        }, me)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        hidMgr = m
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        // The mode changes in the game (the library writes gamepadMode) and the game starts and quits on its own:
        // re-check every 2 s.
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.shownKey != self.modeKey else { return }
            self.updateMenu()
        }
        GCController.shouldMonitorBackgroundEvents = true
        Game.migrate()
        Game.prune()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateMenu()
        setupHID()
        // macOS connects controllers asynchronously: the menu is refreshed on these events and on every open.
        for n in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.updateMenu() }
        }
        maintain()
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.maintain() }
    }

    // In a copy PoE2Pad is kept in (installedApps), after a game update the real library is back, or a library from
    // an earlier PoE2Pad version is in place: install again, at launch and once a minute. The menu and the icon
    // badge are refreshed too: the game can be updated, moved or deleted while PoE2Pad runs.
    func maintain() {
        for app in Game.copies where Game.installedApps.contains(app.path) && Game.presence(app) == .here
            && [.original, .outdated].contains(Game.state(app)) { try? Game.install(app) }
        if lastCheck.map({ Date().timeIntervalSince($0) > 86400 }) ?? true { checkUpdate(manual: false) }
        updateMenu()
    }

    // Automatic (at launch and once a day, from maintain): only a newer version shows, as the badge and the menu item.
    // Manual (the menu item): the menu, closed by the click, opens again with the check and then its result under the
    // item; the latest version and a failure are cleared once the menu is closed.
    var update = Update.idle, lastCheck: Date?
    let updateSession = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    func checkUpdate(manual: Bool) {
        if case .checking = update { return }
        let before = update
        lastCheck = Date()
        update = .checking
        updateMenu()
        var req = URLRequest(url: releasesLatest, timeoutInterval: 15)
        req.httpMethod = "HEAD"
        updateSession.dataTask(with: req) { [weak self] _, resp, err in onMain { [weak self] in
            guard let self else { return }
            let http = resp as? HTTPURLResponse
            let to = http?.value(forHTTPHeaderField: "Location").flatMap { URL(string: $0, relativeTo: releasesLatest) }?.absoluteURL
            if let to, to.lastPathComponent.hasPrefix("v") {
                let v = String(to.lastPathComponent.dropFirst())
                self.update = isNewer(v, than: appVersion) ? .available(version: v, page: to) : manual ? .latest : .idle
            } else if case .available = before {
                self.update = before  // a failed check keeps a version found earlier
            } else {
                self.update = manual ? .failed(err?.localizedDescription ?? String(format: L("GitHub answered %d"), http?.statusCode ?? 0)) : .idle
            }
            self.updateMenu()
        } }.resume()
    }
    @objc func updateAction() {
        if case .available(_, let page) = update { item.menu?.cancelTracking(); NSWorkspace.shared.open(page) } else { checkUpdate(manual: true) }
    }

    @objc func toggleInstall() {
        guard let app = Game.current, present(app) else { return }
        do {
            if Game.state(app) == .current { try Game.uninstall(app); Game.keep(app, false) }
            else { try Game.install(app); Game.keep(app, true) }
            Game.currentGame = app.path  // a copy taken by default becomes the chosen one
        } catch {
            item.menu?.cancelTracking()  // the item keeps the menu open; the alert needs it closed
            let ns = error as NSError
            let denied = ns.code == NSFileWriteNoPermissionError || (ns.domain == NSPOSIXErrorDomain && [EPERM, EACCES].contains(Int32(ns.code)))
            let a = NSAlert()
            a.messageText = L("Could not change the game files")
            a.informativeText = denied
                ? L("macOS did not allow PoE2Pad to change the files of another app. Turn on PoE2Pad in System Settings: "
                    + "“Privacy & Security → App Management”, then try again.")
                : error.localizedDescription
            if denied { a.addButton(withTitle: L("Open Settings")); a.addButton(withTitle: L("Cancel")) }
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() == .alertFirstButtonReturn && denied {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!)
            }
        }
        updateMenu()
    }

    // A copy that is not found automatically. It becomes the current one.
    @objc func addCopy() {
        let p = NSOpenPanel()
        p.message = L("Choose the Path of Exile 2 app")
        p.prompt = L("Choose")
        p.allowedContentTypes = [.application]
        p.directoryURL = Game.current?.deletingLastPathComponent() ?? URL(fileURLWithPath: "/Applications")
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let url = p.url else { return }
        guard Game.supported(url) else {
            let a = NSAlert()
            a.messageText = L("This version of the game is not supported")
            a.informativeText = String(format: L("“%@” has no libsteam_api.dylib library, which PoE2Pad uses to connect to the game."), url.lastPathComponent)
            a.runModal()
            return
        }
        if !Game.copies.map(\.path).contains(url.path) { Game.gameApps.append(url.path) }
        Game.currentGame = url.path
        updateMenu()
    }
    @objc func selectCopy(_ sender: NSMenuItem) {
        guard let p = sender.representedObject as? String, present(URL(fileURLWithPath: p)) else { return }
        Game.currentGame = p
        updateMenu()
    }
    @objc func switchToRunning() {
        guard let r = Game.running else { return }
        if !Game.copies.map(\.path).contains(r.app.path) { Game.gameApps.append(r.app.path) }
        Game.currentGame = r.app.path
        updateMenu()
    }
    @objc func copyRunningPath() {
        guard let r = Game.running else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(r.app.path, forType: .string)
    }
    @objc func removeFromList() {
        guard let app = Game.current else { return }
        Game.forget(app.path)
        updateMenu()
    }
    // An action on a copy deleted while PoE2Pad runs: the copy leaves the lists, with a message.
    func present(_ app: URL) -> Bool {
        guard Game.presence(app) == .gone else { return true }
        Game.forget(app.path)
        item.menu?.cancelTracking()
        let a = NSAlert()
        a.messageText = L("Game copy not found")
        a.informativeText = String(format: L("The copy “%@” was moved or deleted. PoE2Pad removed it from the list of game copies."),
                                   (app.path as NSString).abbreviatingWithTildeInPath)
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
        updateMenu()
        return false
    }

    // Mode at game start (startGamepad; if missing, gamepadMode from earlier versions). The library reads it once
    // at game start; during the game the mode changes in the game options and the library writes it to gamepadMode.
    var startGamepad: Bool {
        let d = UserDefaults.standard
        return d.object(forKey: "startGamepad") as? Bool ?? d.object(forKey: "gamepadMode") as? Bool ?? true
    }
    var gamepadMode: Bool { UserDefaults.standard.object(forKey: "gamepadMode") as? Bool ?? true }
    // Known only while the running game has the library loaded with its hooks installed.
    var liveMode: Bool? {
        guard let r = Game.running, let m = Game.loaded, m.pid == r.pid, m.hooked else { return nil }
        return gamepadMode
    }
    // The model of each player's controller, one per line ("" for no player), written by the library to a file: writing
    // the preferences from the game process made the game crash.
    var players: [String] {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/PoE2Pad/players")
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return s.components(separatedBy: "\n").prefix(2).map { String($0) }
    }
    var coopActive: Bool { liveMode != nil && players.count == 2 && !players[1].isEmpty }
    var modeKey: String {
        let run = Game.running.map { "\($0.app.path) \($0.pid)" } ?? ""
        return "\(String(describing: liveMode))\(startGamepad)\(liveMode != nil ? players.joined(separator: "|") : "")\(run)\(String(describing: Game.loaded))"
    }
    // The library swaps the players' controllers when this counter changes.
    @objc func swapPlayers() {
        let d = UserDefaults.standard
        d.set(d.integer(forKey: "swapPlayers") + 1, forKey: "swapPlayers")
        d.synchronize()
    }

    @objc func toggleStart() {
        UserDefaults.standard.set(!startGamepad, forKey: "startGamepad")
        UserDefaults.standard.synchronize()
        updateMenu()
    }

    // The log is written by the library in the game (the "logging" preference, off by default).
    let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PoE2Pad/gamepad.log")
    var logging: Bool { UserDefaults.standard.object(forKey: "logging") as? Bool ?? false }
    @objc func toggleLog() {
        UserDefaults.standard.set(!logging, forKey: "logging")
        UserDefaults.standard.synchronize()
        updateMenu()
    }
    @objc func showLog() {
        let dir = logURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: logURL.path) { NSWorkspace.shared.activateFileViewerSelecting([logURL]) }
        else { NSWorkspace.shared.open(dir) }
    }

    // An item of a submenu with a numeric preference (button icons, cursor): the value is in representedObject.
    @objc func setChoice(_ sender: NSMenuItem) {
        guard let key = choiceItems.first(where: { $0.0 === sender })?.1 else { return }
        UserDefaults.standard.set(Int(sender.representedObject as? String ?? "") ?? 0, forKey: key)
        UserDefaults.standard.synchronize()
        updateMenu()
    }

    // The titles change in place (updateMenu): the menu keeps its items and stays open.
    @objc func setLang(_ sender: NSMenuItem) {
        let code = sender.representedObject as? String
        UserDefaults.standard.set(code, forKey: "language")
        setLanguage(code)
        updateMenu()
    }

    // The menu is built once and its items are updated in place: a recreated menu would close if it were open.
    var startItem: NSMenuItem!, liveItem: NSMenuItem!, logItem: NSMenuItem!, gameItem: NSMenuItem!, installItem: NSMenuItem!, updateItem: NSMenuItem!, quitItem: NSMenuItem!
    var stayItems = [NSMenuItem]()  // items that keep the menu open (StayOpenItemView)
    var fixedTitles = [(NSMenuItem, String)]()  // items whose title is a fixed string, set in the current language
    func fixed(_ it: NSMenuItem, _ key: String) -> NSMenuItem { fixedTitles.append((it, key)); return it }
    func stay(_ it: NSMenuItem) -> NSMenuItem { _ = StayOpenItemView(it); stayItems.append(it); return it }
    var padItems = [NSMenuItem]()  // controller rows at the top of the menu
    var padCount = 0  // connected controllers, as of the last menu update
    var swapItem: NSMenuItem!, swapSeparator: NSMenuItem!  // shown in local co-op only
    var shownKey: String?
    var choiceItems = [(NSMenuItem, String)](), langItems = [NSMenuItem]()  // choiceItems: (item, preference key)
    // The running game when it is not the current copy: its path and state, with a switch to it.
    var runItem: NSMenuItem!, switchItem: NSMenuItem!, copyPathItem: NSMenuItem!, runSeparator: NSMenuItem!
    // The Game Copy submenu: one row per copy at the top (the current one checked), then the actions.
    var copyMenu: NSMenu!, copyItems = [NSMenuItem](), copySeparator: NSMenuItem!, forgetItem: NSMenuItem!

    // "path · version, build" of a copy, under the game support line.
    func place(_ app: URL) -> String {
        let p = (app.path as NSString).abbreviatingWithTildeInPath
        return Game.version(app).map { p + " · " + String(format: L("version %@, build %@"), $0.version, $0.build) } ?? p
    }
    // "path · version, build · state" of a copy, in its row and under the running game.
    func copyNote(_ app: URL) -> String {
        let s: String
        switch Game.presence(app) {
        case .offline: s = String(format: L("disk “%@” not connected"), Game.volume(app))
        case .gone: s = L("not found")
        case .here: s = L([.noGame: "not supported", .original: "PoE2Pad not installed", .current: "PoE2Pad installed",
                           .outdated: "PoE2Pad: previous version"][Game.state(app)]!)
        }
        return place(app) + " · " + s
    }
    func updateCopyItems(current: URL?, running: URL?) {
        let apps = Game.copies
        while copyItems.count < apps.count {
            let it = NSMenuItem(title: "", action: #selector(selectCopy(_:)), keyEquivalent: "")
            it.target = self
            _ = StayOpenItemView(it)
            copyMenu.insertItem(it, at: copyItems.count)
            copyItems.append(it)
        }
        while copyItems.count > apps.count { copyMenu.removeItem(copyItems.removeLast()) }
        copySeparator.isHidden = apps.isEmpty
        for (it, app) in zip(copyItems, apps) {
            it.title = app.path.contains("/steamapps/common/") ? "Steam" : app.deletingPathExtension().lastPathComponent
            it.representedObject = app.path
            it.state = app.path == current?.path ? .on : .off
            let v = it.view as? StayOpenItemView
            v?.note = copyNote(app) + (app.path == running?.path ? " · " + L("running") : "")
            v?.sync()
        }
    }

    func updateMenu() {
        if item.menu == nil { buildMenu() }
        let cur = Game.current, presence = cur.map(Game.presence)
        let st = cur != nil && presence == .here ? Game.state(cur!) : .noGame
        let run = Game.running
        shownKey = modeKey
        let live = liveMode
        let shown = live ?? startGamepad  // the mode in the game, or the start mode when the game is not running
        let stateText = cur == nil ? L("Path of Exile 2 not found") : presence == .offline ? L("Game copy unavailable")
            : presence == .gone ? L("Game copy not found")
            : L([.noGame: "This version of the game is not supported", .original: "Game support: not installed",
                 .current: "Game support: installed", .outdated: "Game support: previous version"][st]!)
        // Action needed: install, update, or choose the game; otherwise a newer PoE2Pad.
        var badge = [.noGame: "questionmark", .original: "arrow.down", .outdated: "arrow.clockwise"][st]
        let modeText = shown ? L("PoE2Pad: controller in game") : L("PoE2Pad: mouse and keyboard")
        var why = stateText  // what the badge is for
        if badge == nil, case .available(let v, _) = update { badge = "arrow.up"; why = String(format: L("PoE2Pad %@ is available"), v) }
        item.button?.title = ""
        item.button?.image = barIcon(gamepad: shown, badge: badge)
        item.button?.toolTip = badge == nil ? modeText : modeText + "\n" + why
        item.button?.setAccessibilityLabel(badge == nil ? modeText : modeText + ". " + why)
        updatePadItems()
        startItem.state = startGamepad ? .on : .off
        // The game runs from the current copy: whether PoE2Pad works in it. From another copy: that copy, with a switch to it.
        let runsCurrent = run != nil && run!.app.path == cur?.path
        if let live { liveItem.title = L(live ? "In game now: controller" : "In game now: mouse and keyboard") }
        else if runsCurrent {
            liveItem.title = Game.loaded?.pid == run!.pid ? L("PoE2Pad could not connect to this game version")
                : [.current, .outdated].contains(st) ? L("Restart the game to turn on PoE2Pad") : L("Game is running without PoE2Pad")
        }
        liveItem.isHidden = live == nil && !runsCurrent
        let other = run != nil && !runsCurrent
        for it in [runItem, switchItem, copyPathItem, runSeparator] as [NSMenuItem] { it.isHidden = !other }
        if let r = run, other {
            let note = copyNote(r.app)
            runItem.toolTip = note
            if #available(macOS 14.4, *) { runItem.subtitle = note }
        }
        // Local co-op: swap the players' controllers; one player in controller mode: move to the next controller.
        let canSwitch = coopActive || (live == true && padCount >= 2)
        swapItem.title = L(coopActive ? "Swap Players' Controllers" : "Switch Controller")
        swapItem.isHidden = !canSwitch
        swapSeparator.isHidden = !canSwitch
        logItem.state = logging ? .on : .off
        for (it, key) in choiceItems {
            let cur = String(UserDefaults.standard.integer(forKey: key))
            it.state = (it.representedObject as? String) == cur ? .on : .off
        }
        let lang = UserDefaults.standard.string(forKey: "language")
        for it in langItems { it.state = (it.representedObject as? String) == lang ? .on : .off }
        gameItem.title = stateText
        let loc = cur.map { presence == .offline ? copyNote($0) : place($0) }
            ?? L("Start the game or add its copy")
        gameItem.toolTip = loc
        if #available(macOS 14.4, *) { gameItem.subtitle = loc }
        installItem.title = L(st == .current ? "Remove from Game" : st == .outdated ? "Update in Game" : "Install in Game")
        // Dimmed with no copy to act on; on a deleted copy the click says so (present).
        installItem.action = cur != nil && presence != .offline && (presence == .gone || st != .noGame) ? #selector(toggleInstall) : nil
        // Only a copy not found automatically, and not while PoE2Pad is in it: there it would stay untracked.
        let canForget = cur.map { !Game.found.map(\.path).contains($0.path) && !(presence == .here && [.current, .outdated].contains(st)) } ?? false
        forgetItem.action = canForget ? #selector(removeFromList) : nil
        updateCopyItems(current: cur, running: run?.app)
        var title = L("Check for Updates…"), note: String? = String(format: L("Version %@"), appVersion)  // under the title
        switch update {
        case .idle: break
        case .checking: note = L("Checking…")
        case .latest: note = String(format: L("Latest version: %@"), appVersion)
        case .failed(let why): note = L("Could not check: ") + why
        case .available(let v, _): title = String(format: L("Download Version %@…"), v)
        }
        updateItem.title = title
        if case .checking = update { updateItem.action = nil } else { updateItem.action = #selector(updateAction) }  // disabled while checking
        (updateItem.view as? StayOpenItemView)?.note = note
        for (it, key) in fixedTitles where it.title != L(key) { it.title = L(key) }
        for it in stayItems { (it.view as? StayOpenItemView)?.sync() }
    }

    func buildMenu() {
        choiceItems = []; langItems = []; padItems = []; stayItems = []; fixedTitles = []
        let m = NSMenu()
        m.addItem(.separator())  // the controller rows go above it (updatePadItems)
        swapItem = NSMenuItem(title: L("Swap Players' Controllers"), action: #selector(swapPlayers), keyEquivalent: "")
        swapItem.target = self
        m.addItem(stay(swapItem))
        swapSeparator = .separator()
        m.addItem(swapSeparator)
        startItem = fixed(NSMenuItem(title: "", action: #selector(toggleStart), keyEquivalent: ""), "Controller at Game Start")
        startItem.target = self
        m.addItem(stay(startItem))
        liveItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        m.addItem(liveItem)
        func choice(_ title: String, _ key: String, _ options: [(String, String)]) {
            let ct = fixed(NSMenuItem(title: "", action: nil, keyEquivalent: ""), title)
            let sub = NSMenu()
            for (v, name) in options {
                let it = fixed(NSMenuItem(title: "", action: #selector(setChoice(_:)), keyEquivalent: ""), name)
                it.target = self; it.representedObject = v
                sub.addItem(stay(it))
                choiceItems.append((it, key))
            }
            ct.submenu = sub
            m.addItem(ct)
        }
        choice("Button Icons", "glyphType", [("0", "Auto"), ("1", "Xbox"), ("2", "PlayStation")])
        choice("Cursor in Controller Mode", "cursorMode",
               [("0", "Hide"), ("1", "Hide When the Mouse Is Idle for 5 Seconds"), ("2", "Show")])
        // One language per translation folder in the app, each named in its own language.
        let lt = fixed(NSMenuItem(title: "", action: nil, keyEquivalent: ""), "Language")
        let lsub = NSMenu()
        let codes = Bundle.main.localizations.filter { $0 != "Base" }
        func native(_ c: String) -> String {
            Locale(identifier: c).localizedString(forIdentifier: c)?.capitalized(with: Locale(identifier: c)) ?? c
        }
        let entries: [(String?, String)] = [(nil, "System")] + codes.map { (Optional($0), native($0)) }.sorted { $0.1 < $1.1 }
        for (code, name) in entries {
            // "System" follows the menu language; the languages are named in their own
            let it = code == nil ? fixed(NSMenuItem(title: "", action: #selector(setLang(_:)), keyEquivalent: ""), name)
                                 : NSMenuItem(title: name, action: #selector(setLang(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = code
            lsub.addItem(stay(it))
            langItems.append(it)
        }
        lt.submenu = lsub
        m.addItem(lt)
        m.addItem(.separator())
        runItem = fixed(NSMenuItem(title: "", action: nil, keyEquivalent: ""), "Game is running from another copy")
        m.addItem(runItem)
        switchItem = fixed(NSMenuItem(title: "", action: #selector(switchToRunning), keyEquivalent: ""), "Switch to Running Game")
        switchItem.target = self
        m.addItem(stay(switchItem))
        copyPathItem = fixed(NSMenuItem(title: "", action: #selector(copyRunningPath), keyEquivalent: ""), "Copy Path")
        copyPathItem.target = self
        m.addItem(copyPathItem)
        runSeparator = .separator()
        m.addItem(runSeparator)
        gameItem = m.addItem(withTitle: "", action: nil, keyEquivalent: "")
        installItem = NSMenuItem(title: "", action: #selector(toggleInstall), keyEquivalent: "")
        installItem.target = self
        m.addItem(stay(installItem))
        let copyTitle = fixed(NSMenuItem(title: "", action: nil, keyEquivalent: ""), "Game Copy")
        copyMenu = NSMenu()
        copyItems = []
        copySeparator = .separator()  // the copy rows go above it (updateCopyItems)
        copyMenu.addItem(copySeparator)
        let add = fixed(NSMenuItem(title: "", action: #selector(addCopy), keyEquivalent: ""), "Add Game Copy…")
        add.target = self
        keepStateColumn(add)
        copyMenu.addItem(add)
        forgetItem = fixed(NSMenuItem(title: "", action: #selector(removeFromList), keyEquivalent: ""), "Remove Copy from List")
        forgetItem.target = self
        copyMenu.addItem(stay(forgetItem))
        copyTitle.submenu = copyMenu
        m.addItem(copyTitle)
        m.addItem(.separator())
        logItem = fixed(NSMenuItem(title: "", action: #selector(toggleLog), keyEquivalent: ""), "Keep Log")
        logItem.target = self
        m.addItem(stay(logItem))
        let show = fixed(NSMenuItem(title: "", action: #selector(showLog), keyEquivalent: ""), "Show Log")
        show.target = self
        m.addItem(show)
        m.addItem(.separator())
        updateItem = NSMenuItem(title: "", action: #selector(updateAction), keyEquivalent: "")
        updateItem.target = self
        m.addItem(stay(updateItem))
        m.addItem(.separator())
        quitItem = fixed(NSMenuItem(title: "", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"), "Quit")
        keepStateColumn(quitItem)
        m.addItem(quitItem)
        m.delegate = self
        item.menu = m
        m.update()  // validates the new items: an item without an action is disabled
    }

    func menuWillOpen(_ menu: NSMenu) { updateMenu() }
    func menuDidClose(_ menu: NSMenu) {  // a shown result of a manual check is not kept
        switch update { case .latest, .failed: update = .idle; updateMenu(); default: break }
    }
}

setLanguage(UserDefaults.standard.string(forKey: "language"))

// Without the menu, on the current copy: PoE2Pad --install | --uninstall (used by build.sh install).
if let cmd = CommandLine.arguments.dropFirst().first, cmd == "--install" || cmd == "--uninstall" {
    Game.migrate()
    Game.prune()
    do {
        guard let app = Game.current else { throw Game.notFound }
        if cmd == "--install" { try Game.install(app) } else { try Game.uninstall(app) }
        Game.keep(app, cmd == "--install")
        Game.currentGame = app.path
        print(L(cmd == "--install" ? "Installed into" : "Removed from"), Game.frameworks(app).path)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data((String(format: L("Error: %@"), error.localizedDescription) + "\n").utf8))
        exit(1)
    }
}

let app = NSApplication.shared
let delegate = Pad()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

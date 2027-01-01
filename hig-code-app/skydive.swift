// Skydive: a glowing ball on the screen that does small jobs in other apps.
//
// The person types a job to the ball. The ball reads the names of the buttons
// and boxes in one app, asks the Claude on this Mac for the next step, glides
// its own cursor there and presses it, and looks again until it is done.
//
// It takes no pictures of the screen and never moves the real mouse. It works
// through the Mac's own "Accessibility" way of reading and pressing, so it can
// only touch the one app it is working in, and only after two yeses: one to
// the ball (for that app, or once for all normal apps), and one to the Mac. Laptop Agent can open the ball but can
// not tell it what to do: a job only ever comes from the box on the ball.

import Cocoa
import Carbon.HIToolbox

// ---- What it may do ----
enum SkyRules {
    static let mostSteps = 40
    // Apps that can run commands, hold passwords, change the Mac's settings,
    // move money, or give other AIs permission. It never works in these.
    private static let never = [
        "local.higcode", "com.apple.terminal", "com.googlecode.iterm2", "dev.warp", "net.kovidgoyal.kitty", "com.mitchellh.ghostty",
        "org.alacritty", "co.zeit.hyper", "com.microsoft.vscode", "com.todesktop", "com.apple.dt.", "com.jetbrains", "com.sublimetext",
        "com.apple.scripteditor2", "com.apple.automator", "com.apple.shortcuts", "com.apple.systempreferences", "com.apple.systemsettings",
        "com.apple.keychainaccess", "com.apple.passwords", "com.apple.activitymonitor", "com.apple.diskutility", "com.apple.console",
        "com.apple.directoryutility", "com.apple.migrateassistant", "com.apple.installer", "com.apple.securityagent", "com.apple.wallet",
        "com.1password", "com.agilebits", "com.bitwarden", "com.lastpass", "com.dashlane", "org.keepassxc",
        "com.anthropic", "com.openai", "com.coinbase", "com.robinhood", "com.ledger", "io.metamask", "com.electron.ollama",
        "com.github.wez", "com.panic.", "com.exafunction", "dev.zed", "com.google.android.studio", "org.vim", "org.gnu.emacs",
        "com.apple.remotedesktop", "com.apple.screensharing", "com.teamviewer", "com.philandro.anydesk", "com.parallels", "com.vmware", "com.utmapp",
        "me.proton.pass", "com.nordpass", "com.keepersecurity", "com.authy", "com.yubico", "org.gnupg", "com.apple.certificateassistant",
        "com.exodus", "io.exodus", "com.binance", "com.kraken", "com.electrum", "com.webull", "com.schwab", "com.etrade", "com.trezor", "io.trezor"
    ]
    // One yes for all apps, kept until the box on the ball is unticked. The
    // apps above stay closed to it, and risky presses are still asked about.
    static var allApps: Bool {
        get { UserDefaults.standard.bool(forKey: "skyAllApps") }
        set { UserDefaults.standard.set(newValue, forKey: "skyAllApps") }
    }
    static func allowed(_ bundle: String) -> Bool {
        let name = bundle.lowercased()
        return !name.isEmpty && !never.contains { name.hasPrefix($0) }
    }
    private static func has(_ text: String, _ words: String) -> Bool {
        text.range(of: words, options: [.regularExpression, .caseInsensitive]) != nil
    }
    // Presses that are asked about first, whatever Claude says about them.
    static func needsYes(_ label: String) -> Bool {
        label.trimmingCharacters(in: .whitespaces).isEmpty
            || has(label, #"\b(delet|eras|remov|trash|bin\b|discard|clear|empty|reset|overwrit|replace|revert|send|sent|repl(y|ies)|forward|post|publish|shar(e|ing)|submit|upload|invit|call|facetime|buy|pay|purchas|order|check ?out|subscri|donat|transfer|withdraw|deposit|trade|sell|install|updat|download|sign|log ?(in|out|off)|unlock|allow|agree|accept|approv|authori[sz]|confirm|permi|quit|shut ?down|restart|block|leave|unfriend|turn (on|off)|enable|disable|move to|export|print)"#)
            || has(label, #"^\s*(ok|okay|yes|continue|proceed|don.t save|save)\s*$"#)
    }
    // Nobody is there to watch it, and no windows can be read.
    static var locked: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false }
    static func secret(_ label: String) -> Bool {
        has(label, #"pass ?(word|code|phrase)|\bpin\b|card ?(number|no)|\bcvv|\bcvc|security code|social security|\bssn\b|passport|routing|account number|verification code|one.time|secret|api key|token"#)
    }
}

// ---- Its eyes and hands ----
final class SkyHands {
    struct Thing {
        let element: AXUIElement
        let role: String, label: String, value: String
        let frame: CGRect
        let press: Bool, type: Bool, select: Bool, menu: Bool, here: Bool
    }
    let app: NSRunningApplication
    private let top: AXUIElement
    private(set) var things: [Thing] = []
    private static let most = 260
    // Some apps list a thing inside itself, so each thing is read only once,
    // and a very big window is not read for longer than a few seconds.
    private var seen = Set<AXUIElement>()
    private var until = Date()
    private func fresh(_ one: AXUIElement) -> Bool { Date() < until && seen.insert(one).inserted }

    init(_ app: NSRunningApplication) {
        self.app = app
        top = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(top, 2)
    }

    // Whether the Mac lets Hig Code work in this app. The app is asked, since
    // the answer can change at any time.
    var open: Bool {
        var role: CFTypeRef?
        return AXUIElementCopyAttributeValue(top, kAXRoleAttribute as CFString, &role) == .success
    }
    // Has the Mac show its own question. From macOS 27.3 on it is about this
    // one app; before that there is only one answer for all apps.
    func askMac() {
        var wish: [CFString: Any] = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true]
        if #available(macOS 27.3, *), let bundle = app.bundleIdentifier {
            wish[SkyHands.one] = bundle
        }
        _ = AXIsProcessTrustedWithOptions(wish as CFDictionary)
    }
    @available(macOS 27.3, *)
    private static var one: CFString { kAXTrustedCheckOptionTargetBundleIdentifier }

    private static let wanted = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                                 kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXFocusedAttribute,
                                 kAXHelpAttribute, kAXPlaceholderValueAttribute]
    private func read(_ one: AXUIElement) -> [Any?] {
        var got: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(one, SkyHands.wanted as CFArray, AXCopyMultipleAttributeOptions(), &got) == .success,
              let list = got as? [AnyObject], list.count == SkyHands.wanted.count else { return Array(repeating: nil, count: SkyHands.wanted.count) }
        return list
    }
    private func child(_ one: AXUIElement, _ name: String) -> AXUIElement? {
        var got: CFTypeRef?
        guard AXUIElementCopyAttributeValue(one, name as CFString, &got) == .success, let found = got,
              CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
        return (found as! AXUIElement)
    }
    private func children(_ one: AXUIElement, _ name: String = kAXChildrenAttribute) -> [AXUIElement] {
        var got: CFTypeRef?
        guard AXUIElementCopyAttributeValue(one, name as CFString, &got) == .success else { return [] }
        return (got as? [AXUIElement]) ?? []
    }
    private func frame(_ at: Any?, _ size: Any?) -> CGRect {
        var point = CGPoint.zero, room = CGSize.zero
        if let at = at as AnyObject?, CFGetTypeID(at) == AXValueGetTypeID() { AXValueGetValue(at as! AXValue, .cgPoint, &point) }
        if let size = size as AnyObject?, CFGetTypeID(size) == AXValueGetTypeID() { AXValueGetValue(size as! AXValue, .cgSize, &room) }
        return CGRect(origin: point, size: room)
    }
    private func can(_ one: AXUIElement, set name: String) -> Bool {
        var yes: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(one, name as CFString, &yes) == .success && yes.boolValue
    }
    private func actions(_ one: AXUIElement) -> [String] {
        var got: CFArray?
        return AXUIElementCopyActionNames(one, &got) == .success ? (got as? [String]) ?? [] : []
    }
    private static func tidy(_ text: String?, _ most: Int) -> String {
        let flat = (text ?? "").split(whereSeparator: { $0.isNewline || $0 == "\t" }).joined(separator: " / ").trimmingCharacters(in: .whitespaces)
        return flat.count > most ? String(flat.prefix(most)) + "…" : flat
    }

    // Everything in the app's front window, and the menus, as numbered lines.
    func look() -> String {
        things = []
        seen = []
        until = Date().addingTimeInterval(6)
        var lines: [String] = []
        let window = child(top, kAXFocusedWindowAttribute) ?? child(top, kAXMainWindowAttribute) ?? children(top, kAXWindowsAttribute).first
        if let window = window {
            let facts = read(window), room = frame(facts[5], facts[6])
            lines.append("Window: \"" + SkyHands.tidy(facts[2] as? String, 120) + "\"")
            _ = fresh(window)
            walk(window, room, 0, &lines)
        } else {
            lines.append("No window is open in this app.")
        }
        let count = lines.count
        until = Date().addingTimeInterval(4)
        if let bar = child(top, kAXMenuBarAttribute) {
            // The first menu is the Apple menu, with Shut Down in it.
            for menu in children(bar).dropFirst() { walkMenu(menu, [], nil, &lines) }
        }
        if lines.count > count { lines.insert("Menus:", at: count) }
        return lines.joined(separator: "\n")
    }

    private static let typing: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
    private static let skipped: Set<String> = [kAXScrollBarRole, kAXGrowAreaRole, kAXSplitterRole, kAXMenuBarRole]
    private func walk(_ one: AXUIElement, _ room: CGRect, _ deep: Int, _ lines: inout [String]) {
        guard deep < 40, things.count < SkyHands.most else { return }
        for kid in children(one) {
            guard things.count < SkyHands.most else { return }
            guard fresh(kid) else { continue }
            let facts = read(kid), role = facts[0] as? String ?? "", sub = facts[1] as? String ?? ""
            // Password boxes are not even looked at.
            if role.isEmpty || SkyHands.skipped.contains(role) || sub == kAXSecureTextFieldSubrole { continue }
            let at = frame(facts[5], facts[6])
            if at.width > 0, at.height > 0, room.width > 0, !at.intersects(room) { continue }
            let typing = SkyHands.typing.contains(role)
            let value = facts[4] as? String ?? (facts[4] as? NSNumber)?.stringValue ?? ""
            let name = [facts[2], facts[3], facts[10], facts[9]].compactMap { $0 as? String }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
            var label = SkyHands.tidy(name, 100)
            let on = facts[7] as? Bool ?? true
            let press = on && actions(kid).contains(kAXPressAction)
            let select = on && !press && (role == kAXRowRole || role == kAXCellRole) && can(kid, set: kAXSelectedAttribute)
            if select && label.isEmpty { label = SkyHands.tidy(words(kid, 0), 120) }
            let secret = typing && SkyRules.secret(label)
            if press || select || (typing && !secret) || (role == kAXStaticTextRole && !(value + label).isEmpty) {
                let type = typing && on && (can(kid, set: kAXValueAttribute) || can(kid, set: kAXSelectedTextAttribute))
                let here = facts[8] as? Bool ?? false
                things.append(Thing(element: kid, role: role, label: label, value: value, frame: at, press: press, type: type,
                                    select: select, menu: false, here: here))
                var line = String(things.count) + " " + role.replacingOccurrences(of: "AX", with: "")
                if !label.isEmpty { line += " \"" + label + "\"" }
                if !value.isEmpty || typing { line += " = \"" + SkyHands.tidy(value, typing ? 1500 : 160) + "\"" }
                if typing && here { line += " (the cursor is here)" }
                if !press && !select && !type { line += " (only to read)" }
                lines.append(line)
            }
            if !typing && !(press && role == kAXButtonRole) && !select { walk(kid, room, deep + 1, &lines) }
        }
    }
    // The words inside a row, which often has no name of its own.
    private func words(_ one: AXUIElement, _ deep: Int) -> String {
        if deep > 4 { return "" }
        var found: [String] = []
        for kid in children(one).prefix(12) {
            let facts = read(kid)
            if let text = (facts[4] as? String) ?? (facts[2] as? String), !text.isEmpty { found.append(text) } else { found.append(words(kid, deep + 1)) }
        }
        return found.filter { !$0.isEmpty }.joined(separator: ", ")
    }
    private func walkMenu(_ one: AXUIElement, _ path: [String], _ bar: CGRect?, _ lines: inout [String]) {
        guard path.count < 4, things.count < SkyHands.most + 200, fresh(one) else { return }
        let facts = read(one), name = SkyHands.tidy(facts[2] as? String, 60), here = path + [name]
        if name.isEmpty || name == "Services" || facts[7] as? Bool == false { return }
        let place = bar ?? frame(facts[5], facts[6])
        let kids = children(one).flatMap { children($0) }
        if kids.isEmpty {
            guard path.count > 0 else { return }
            things.append(Thing(element: one, role: kAXMenuItemRole, label: here.joined(separator: " > "), value: "", frame: place,
                                press: true, type: false, select: false, menu: true, here: false))
            lines.append(String(things.count) + " " + here.joined(separator: " > "))
        } else {
            for kid in kids { walkMenu(kid, here, place, &lines) }
        }
    }

    // The thing may have changed since it was read: then it is left alone.
    private func same(_ thing: Thing) -> Bool {
        let facts = read(thing.element)
        guard facts[0] as? String == thing.role, facts[1] as? String != kAXSecureTextFieldSubrole else { return false }
        if thing.menu { return thing.label.hasSuffix(SkyHands.tidy(facts[2] as? String, 60)) }
        let name = [facts[2], facts[3], facts[10], facts[9]].compactMap { $0 as? String }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        let label = SkyHands.tidy(name, 100)
        return (thing.select && label.isEmpty ? SkyHands.tidy(words(thing.element, 0), 120) : label) == thing.label
    }
    func press(_ thing: Thing) -> String {
        guard same(thing) else { return "It changed before it could be pressed. Look at the new list." }
        let went = thing.select ? AXUIElementSetAttributeValue(thing.element, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                                : AXUIElementPerformAction(thing.element, kAXPressAction as CFString)
        // A press that opens a box can hold the app up, so it says it has no
        // answer yet. The next look shows what came of it.
        return went == .success || went == .cannotComplete ? "Pressed." : "The press did not work."
    }
    func enter(_ thing: Thing) -> String {
        guard same(thing) else { return "It changed before Return could be pressed. Look at the new list." }
        return AXUIElementPerformAction(thing.element, kAXConfirmAction as CFString) == .success ? "Pressed Return." : "Return did not work there. Try a button."
    }
    func type(_ thing: Thing, _ text: String, replace: Bool) -> String {
        guard same(thing) else { return "It changed before it could be written in. Look at the new list." }
        func now() -> String { read(thing.element)[4] as? String ?? "" }
        // Apps take a moment to show what was written, so it is waited for.
        func became(_ want: String) -> Bool {
            for _ in 0..<12 {
                if now() == want { return true }
                usleep(50_000)
            }
            return false
        }
        let before = now(), want = replace ? text : before + text
        AXUIElementSetAttributeValue(thing.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        usleep(80_000)
        // A small box, or one that is swapped whole, is set in one go. In a big
        // one the words are put in at the end, so what was there keeps its looks.
        if replace || thing.role != kAXTextAreaRole {
            AXUIElementSetAttributeValue(thing.element, kAXValueAttribute as CFString, want as CFString)
        } else {
            var end = CFRange(location: (before as NSString).length, length: 0)
            if let spot = AXValueCreate(.cfRange, &end) {
                AXUIElementSetAttributeValue(thing.element, kAXSelectedTextRangeAttribute as CFString, spot)
            }
            AXUIElementSetAttributeValue(thing.element, kAXSelectedTextAttribute as CFString, text as CFString)
        }
        if became(want) { return "Written." }
        if before.isEmpty && now().isEmpty {
            AXUIElementSetAttributeValue(thing.element, kAXValueAttribute as CFString, want as CFString)
            if became(want) { return "Written." }
        }
        let after = now()
        return after == before ? "The writing did not go in." : "Written, but the box now says something a little different. Check it in the list."
    }
}

// ---- Its thinking: the Claude on this Mac ----
// One Claude stays on for the whole job, so each step comes quickly. It has no
// tools at all: the only thing it can do is answer with the next step.
final class SkyBrain {
    struct Fault: Error { let words: String }
    private let run = Process(), into = Pipe(), out = Pipe()
    private var waiting = Data()
    private let room: URL

    static func findClaude() -> String? {
        let home = NSHomeDirectory()
        return [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", home + "/.claude/local", home + "/.npm-global/bin"]
            .map { $0 + "/claude" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    init() throws {
        guard let claude = SkyBrain.findClaude() else {
            throw Fault(words: "I need Claude Code on this Mac to think with. Get it from claude.com/claude-code and log in.")
        }
        guard let file = Bundle.main.url(forResource: "skydive", withExtension: "txt"), let brief = try? String(contentsOf: file, encoding: .utf8) else {
            throw Fault(words: "Hig Code is missing a file. Download it again.")
        }
        room = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: room, withIntermediateDirectories: true)
        run.executableURL = URL(fileURLWithPath: claude)
        run.arguments = ["-p", "--model", "sonnet", "--tools", "", "--strict-mcp-config", "--no-session-persistence",
                         "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--system-prompt", brief]
        run.currentDirectoryURL = room
        var world = ProcessInfo.processInfo.environment
        world["PATH"] = (claude as NSString).deletingLastPathComponent + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        run.environment = world
        run.standardInput = into
        run.standardOutput = out
        run.standardError = FileHandle.nullDevice
        // A Claude that has stopped must not take Hig Code down with it.
        _ = fcntl(into.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try run.run() } catch { throw Fault(words: "Claude would not start.") }
    }
    func stop() {
        if run.isRunning { run.terminate() }
        try? FileManager.default.removeItem(at: room)
    }

    func next(_ text: String) throws -> [String: Any] {
        let asked: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": text]]]]
        var line = try JSONSerialization.data(withJSONObject: asked)
        line.append(10)
        let late = DispatchWorkItem { [run] in if run.isRunning { run.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: late)
        defer { late.cancel() }
        do { try into.fileHandleForWriting.write(contentsOf: line) } catch { throw Fault(words: "Claude stopped. Try again.") }
        while true {
            while let end = waiting.firstIndex(of: 10) {
                let one = waiting[waiting.startIndex..<end]
                waiting = Data(waiting[waiting.index(after: end)...])
                guard let said = try? JSONSerialization.jsonObject(with: one) as? [String: Any], said["type"] as? String == "result" else { continue }
                let words = said["result"] as? String ?? ""
                if said["is_error"] as? Bool == true {
                    let login = words.range(of: "log ?in|auth|API key", options: [.regularExpression, .caseInsensitive]) != nil
                    throw Fault(words: login ? "Claude is not logged in. Open Hig Code, type claude, and log in." : "Claude could not answer: " + String(words.prefix(140)))
                }
                guard let from = words.firstIndex(of: "{"), let to = words.lastIndex(of: "}"), from < to,
                      let step = try? JSONSerialization.jsonObject(with: Data(words[from...to].utf8)) as? [String: Any] else { return [:] }
                return step
            }
            let more = out.fileHandleForReading.availableData
            if more.isEmpty { throw Fault(words: "Claude stopped. Try again.") }
            waiting.append(more)
        }
    }
}

// ---- Its cursor ----
final class SkyCursor {
    private let panel: NSPanel
    private let drop = CAShapeLayer(), ring = CAShapeLayer()
    private var timer: Timer?
    private var at = CGPoint.zero
    private static let size: CGFloat = 96

    init() {
        let size = SkyCursor.size
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: size, height: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let view = NSView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        view.wantsLayer = true
        panel.contentView = view
        // An arrow whose tip is the middle of the little window.
        let arrow = CGMutablePath(), c = size / 2
        arrow.move(to: CGPoint(x: c, y: c))
        arrow.addLine(to: CGPoint(x: c + 6, y: c - 25))
        arrow.addLine(to: CGPoint(x: c + 12, y: c - 14))
        arrow.addLine(to: CGPoint(x: c + 24, y: c - 12))
        arrow.closeSubpath()
        drop.path = arrow
        drop.fillColor = SkyBall.tint.cgColor
        drop.strokeColor = NSColor.white.cgColor
        drop.lineWidth = 2
        drop.lineJoin = .round
        drop.shadowColor = SkyBall.tint.cgColor
        drop.shadowOpacity = 1
        drop.shadowRadius = 9
        drop.shadowOffset = .zero
        ring.path = CGPath(ellipseIn: CGRect(x: -16, y: -16, width: 32, height: 32), transform: nil)
        ring.position = CGPoint(x: c, y: c)
        ring.fillColor = nil
        ring.strokeColor = SkyBall.tint.cgColor
        ring.lineWidth = 3
        ring.opacity = 0
        view.layer?.addSublayer(ring)
        view.layer?.addSublayer(drop)
    }
    private func place() { panel.setFrameOrigin(NSPoint(x: at.x - SkyCursor.size / 2, y: at.y - SkyCursor.size / 2)) }
    func show(from: CGPoint) {
        if !panel.isVisible { at = from; place(); panel.orderFrontRegardless() }
    }
    func hide() { timer?.invalidate(); panel.orderOut(nil) }

    // Glides along a soft curve, then a ring shows the press.
    func glide(to: CGPoint, then: @escaping () -> Void) {
        timer?.invalidate()
        let from = at, far = hypot(to.x - from.x, to.y - from.y), began = CACurrentMediaTime()
        let time = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.01 : min(0.9, 0.35 + Double(far) / 2200)
        let bend = CGPoint(x: (from.x + to.x) / 2 - (to.y - from.y) * 0.18, y: (from.y + to.y) / 2 + (to.x - from.x) * 0.18)
        timer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] tick in
            guard let self = self else { tick.invalidate(); return }
            let part = min(1, (CACurrentMediaTime() - began) / time), t = CGFloat(part * part * (3 - 2 * part)), u = 1 - t
            self.at = CGPoint(x: u * u * from.x + 2 * u * t * bend.x + t * t * to.x, y: u * u * from.y + 2 * u * t * bend.y + t * t * to.y)
            self.place()
            if part >= 1 { tick.invalidate(); self.pulse(); then() }
        }
    }
    private func pulse() {
        let grow = CABasicAnimation(keyPath: "transform.scale"), fade = CABasicAnimation(keyPath: "opacity"), both = CAAnimationGroup()
        grow.fromValue = 0.3; grow.toValue = 1.35
        fade.fromValue = 1; fade.toValue = 0
        both.animations = [grow, fade]
        both.duration = 0.45
        ring.add(both, forKey: "pulse")
    }
}

// ---- The ball ----
private final class SkyPanel: NSPanel { override var canBecomeKey: Bool { true } }

final class SkyBall: NSObject, NSTextFieldDelegate {
    static let tint = NSColor(red: 0.25, green: 0.62, blue: 1, alpha: 1)
    private let panel: SkyPanel
    private let orb = CAGradientLayer()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let box = NSTextField()
    private let go = NSButton(title: "Go", target: nil, action: nil)
    private let yes = NSButton(title: "Yes", target: nil, action: nil)
    private let no = NSButton(title: "No", target: nil, action: nil)
    private let every = NSButton(title: "Yes to all apps", target: nil, action: nil)
    private let halt = NSButton(title: "Stop", target: nil, action: nil)
    private let free = NSButton(checkboxWithTitle: "Use all my normal apps without asking", target: nil, action: nil)
    private let boxRow = NSStackView(), askRow = NSStackView(), all = NSStackView()
    var onJob: ((String) -> Void)?
    var onAnswer: ((Bool) -> Void)?
    var onEvery: (() -> Void)?
    var onStop: (() -> Void)?
    var onClose: (() -> Void)?

    override init() {
        panel = SkyPanel(contentRect: NSRect(x: 0, y: 0, width: 330, height: 150), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.title = "Skydive"

        let card = NSView()
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(red: 0.08, green: 0.10, blue: 0.14, alpha: 0.97).cgColor
        card.layer?.cornerRadius = 22
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        panel.contentView = card

        let ball = NSView()
        ball.wantsLayer = true
        orb.type = .radial
        orb.colors = [NSColor.white.cgColor, SkyBall.tint.cgColor, NSColor(red: 0.10, green: 0.25, blue: 0.85, alpha: 1).cgColor]
        orb.locations = [0, 0.45, 1]
        orb.startPoint = CGPoint(x: 0.38, y: 0.66)
        orb.endPoint = CGPoint(x: 1, y: 0)
        orb.frame = CGRect(x: 4, y: 4, width: 36, height: 36)
        orb.cornerRadius = 18
        orb.shadowColor = SkyBall.tint.cgColor
        orb.shadowOpacity = 0.9
        orb.shadowRadius = 9
        orb.shadowOffset = .zero
        orb.masksToBounds = false
        ball.layer?.addSublayer(orb)
        ball.widthAnchor.constraint(equalToConstant: 44).isActive = true
        ball.heightAnchor.constraint(equalToConstant: 44).isActive = true

        let title = NSTextField(labelWithString: "Skydive")
        title.font = .systemFont(ofSize: 17, weight: .bold)
        let shut = NSButton(title: "✕", target: self, action: #selector(close))
        shut.isBordered = false
        shut.setAccessibilityLabel("Close Skydive")
        let space = NSView()
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        let head = NSStackView(views: [ball, title, space, shut])

        status.font = .systemFont(ofSize: 13)
        status.textColor = NSColor.white.withAlphaComponent(0.85)
        status.isSelectable = false
        status.preferredMaxLayoutWidth = 298
        box.placeholderString = "What should I do?"
        box.font = .systemFont(ofSize: 14)
        box.bezelStyle = .roundedBezel
        box.target = self
        box.action = #selector(send)
        box.cell?.sendsActionOnEndEditing = false
        box.setAccessibilityLabel("What should Skydive do?")
        for (button, action) in [(go, #selector(send)), (yes, #selector(sayYes)), (no, #selector(sayNo)), (every, #selector(sayEvery)), (halt, #selector(stop))] {
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
        }
        yes.bezelColor = SkyBall.tint
        free.target = self
        free.action = #selector(setFree)
        free.toolTip = "Password apps, Terminal and System Settings stay off limits."
        boxRow.setViews([box, go], in: .leading)
        askRow.setViews([yes, every, no], in: .leading)
        all.setViews([head, status, boxRow, free, askRow, halt], in: .top)
        all.orientation = .vertical
        all.alignment = .leading
        all.spacing = 10
        all.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 16, right: 16)
        all.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(all)
        NSLayoutConstraint.activate([
            all.topAnchor.constraint(equalTo: card.topAnchor), all.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            all.trailingAnchor.constraint(equalTo: card.trailingAnchor), all.widthAnchor.constraint(equalToConstant: 330),
            head.widthAnchor.constraint(equalToConstant: 298), boxRow.widthAnchor.constraint(equalToConstant: 298)
        ])
        rest("Tell me a job for this Mac, like “make a shopping list in Notes”. Press Escape any time to stop me.")
        if let screen = NSScreen.main?.visibleFrame { panel.setFrameOrigin(NSPoint(x: screen.maxX - 354, y: screen.minY + 24)) }
    }

    private func fit() {
        all.layoutSubtreeIfNeeded()
        let tall = all.fittingSize.height, old = panel.frame
        panel.setFrame(NSRect(x: old.minX, y: old.minY, width: 330, height: tall), display: true)
    }
    private func beat(_ fast: Bool) {
        orb.removeAnimation(forKey: "beat")
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return }
        let beat = CABasicAnimation(keyPath: "transform.scale")
        beat.fromValue = 0.92
        beat.toValue = fast ? 1.12 : 1.02
        beat.duration = fast ? 0.45 : 1.6
        beat.autoreverses = true
        beat.repeatCount = .infinity
        orb.add(beat, forKey: "beat")
    }
    var middle: CGPoint { CGPoint(x: panel.frame.minX + 38, y: panel.frame.maxY - 34) }
    func show() {
        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(box)
    }
    func rest(_ text: String) {
        status.stringValue = text
        boxRow.isHidden = false; askRow.isHidden = true; halt.isHidden = true
        free.isHidden = false
        free.state = SkyRules.allApps ? .on : .off
        beat(false); fit()
    }
    func busy(_ text: String) {
        status.stringValue = text
        boxRow.isHidden = true; askRow.isHidden = true; halt.isHidden = false; free.isHidden = true
        beat(true); fit()
    }
    // A question with two buttons. Neither is picked by pressing Return, so a
    // yes is always a real press.
    func question(_ text: String, _ first: String, _ second: String, all offer: Bool = false) {
        every.isHidden = !offer
        status.stringValue = text
        yes.title = first; no.title = second
        boxRow.isHidden = true; askRow.isHidden = false; halt.isHidden = false; free.isHidden = true
        beat(false); fit()
        panel.orderFrontRegardless()
    }
    func wonder(_ text: String) {
        rest(text)
        halt.isHidden = false
        fit()
        show()
    }
    func away() { panel.orderOut(nil) }
    @objc private func send() {
        let text = box.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || boxRow.isHidden { return }
        box.stringValue = ""
        onJob?(String(text.prefix(2000)))
    }
    @objc private func sayYes() { onAnswer?(true) }
    @objc private func sayNo() { onAnswer?(false) }
    @objc private func sayEvery() { onEvery?() }
    @objc private func setFree() { SkyRules.allApps = free.state == .on }
    @objc private func stop() { onStop?() }
    @objc private func close() { onClose?() }
}

// ---- A job from start to end ----
final class Skydive {
    private let ball = SkyBall(), cursor = SkyCursor()
    private let lock = NSCondition()
    private var turn = 0                // goes up when a job starts or stops
    private var answer: Bool?
    private var words: String?
    private var wondering = false
    private var brain: SkyBrain?
    private var key: EventHotKeyRef?
    private static weak var live: Skydive?
    private static var listening = false
    private(set) var working = false
    // What Laptop Agent's token bar allows. Each answer from Claude is a step,
    // and each step takes a share of the week's tokens. The steps used are
    // written to a file, which Laptop Agent reads to move its bar.
    struct Grant { let id: String, steps: Int?, share: Double }
    private var grant: Grant?
    private var used = 0
    private var count: URL?
    private var jobSteps = 0
    var onClose: (() -> Void)?
    private struct Stopped: Error {}

    init() {
        ball.onJob = { [weak self] text in self?.hear(text) }
        ball.onAnswer = { [weak self] yes in self?.tell { self?.answer = yes } }
        ball.onEvery = { [weak self] in
            SkyRules.allApps = true
            self?.tell { self?.answer = true }
        }
        ball.onStop = { [weak self] in self?.stop("Stopped. What next?") }
        ball.onClose = { [weak self] in self?.close() }
        Skydive.live = self
    }
    func show() { ball.show() }
    // steps is nil for the Creator, who never runs out.
    func allow(_ new: Grant?) {
        grant = new
        used = 0
        count = new.map { URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/LaptopAgent/sky/" + $0.id) }
        if new == nil && !working { ball.rest("Open me with the Skydive button in Laptop Agent, so I know how many tokens you have. If you just did, press Update there first.") }
    }
    private static let ranOut = "You ran out of tokens for Skydive. When you have more, press Skydive in Laptop Agent again."
    private var empty: Bool { grant == nil || (grant?.steps).map { used >= $0 } == true }
    private func countStep(_ more: Int = 1) {
        used += more
        jobSteps += more
        if let count = count { try? String(used).write(to: count, atomically: true, encoding: .utf8) }
    }
    private var cost: String {
        guard let grant = grant, grant.steps != nil, jobSteps > 0 else { return "" }
        return "\n\nThat used about \(Int((Double(jobSteps) * grant.share).rounded()))% of your week's tokens."
    }
    func close() {
        stop("")
        ball.away()
        onClose?()
    }

    private func tell(_ change: () -> Void) { lock.lock(); change(); lock.broadcast(); lock.unlock() }
    private func hear(_ text: String) {
        if working {
            if wondering { tell { words = text } }
            return
        }
        if empty { ball.rest(grant == nil ? "Press the Skydive button in Laptop Agent first." : Skydive.ranOut); return }
        working = true
        jobSteps = 0
        tell { turn += 1; answer = nil; words = nil }
        let mine = turn
        holdEscape(true)
        ball.busy("Thinking…")
        Thread.detachNewThread { [weak self] in self?.work(text, mine) }
    }
    func stop(_ note: String) {
        guard working else { return }
        tell { turn += 1 }
        brain?.stop()
        finish(note)
    }
    private func finish(_ note: String) {
        working = false
        wondering = false
        brain = nil
        holdEscape(false)
        cursor.hide()
        ball.rest(note + (note.isEmpty ? "" : cost))
    }

    // Escape stops it from anywhere, but only while it is working. The rest of
    // the time the Escape key belongs to whatever app is in front.
    private func holdEscape(_ on: Bool) {
        if !on {
            if let key = key { UnregisterEventHotKey(key) }
            key = nil
            return
        }
        if !Skydive.listening {
            Skydive.listening = true
            var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetEventDispatcherTarget(), { _, _, _ in
                DispatchQueue.main.async { Skydive.live?.stop("Stopped. What next?") }
                return noErr
            }, 1, &kind, nil, nil)
        }
        RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: 0x534B5944, id: 1), GetEventDispatcherTarget(), 0, &key)
    }

    // ---- From here on it runs beside the app, so nothing freezes ----
    private func onMain<T>(_ mine: Int, _ what: () -> T) throws -> T {
        try DispatchQueue.main.sync {
            if mine != turn { throw Stopped() }
            return what()
        }
    }
    private func wait(_ mine: Int, until ready: () -> Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        while mine == turn && !ready() { lock.wait() }
        if mine != turn { throw Stopped() }
    }
    private func rest(_ mine: Int, _ seconds: Double) throws {
        let end = Date().addingTimeInterval(seconds)
        lock.lock()
        defer { lock.unlock() }
        while mine == turn && Date() < end { lock.wait(until: end) }
        if mine != turn { throw Stopped() }
    }
    private func ask(_ mine: Int, _ text: String, _ yes: String = "Yes", _ no: String = "No", all: Bool = false) throws -> Bool {
        try onMain(mine) { answer = nil; ball.question(text, yes, no, all: all) }
        try wait(mine) { answer != nil }
        return answer == true
    }
    private func glide(_ mine: Int, _ thing: SkyHands.Thing) throws {
        let done = DispatchSemaphore(value: 0)
        try onMain(mine) {
            // The Mac counts from the top of the main screen here, and from
            // the bottom everywhere else.
            let tall = NSScreen.screens.first?.frame.maxY ?? 0
            var to = CGPoint(x: thing.frame.midX, y: tall - thing.frame.midY)
            if thing.type { to = CGPoint(x: thing.frame.minX + min(40, thing.frame.width / 2), y: tall - thing.frame.minY - min(20, thing.frame.height / 2)) }
            cursor.show(from: ball.middle)
            if thing.frame.width > 0 { cursor.glide(to: to) { done.signal() } } else { done.signal() }
        }
        _ = done.wait(timeout: .now() + 2)
        try onMain(mine) {}
    }

    static func appsHere() -> [String: URL] {
        var found: [String: URL] = [:]
        for place in [NSHomeDirectory() + "/Applications", "/Applications", "/System/Applications", "/System/Applications/Utilities"] {
            for file in (try? FileManager.default.contentsOfDirectory(atPath: place)) ?? [] where file.hasSuffix(".app") {
                let url = URL(fileURLWithPath: place).appendingPathComponent(file)
                if let bundle = Bundle(url: url)?.bundleIdentifier, SkyRules.allowed(bundle) { found[String(file.dropLast(4))] = url }
            }
        }
        // Safari lives somewhere else on newer Macs.
        if found["Safari"] == nil, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") { found["Safari"] = url }
        return found
    }

    // What to press in System Settings. From macOS 27.3 on, Hig Code has to be
    // added and then given each app in a second window. If no app is picked
    // there, the Mac takes Hig Code off the list again without a word.
    static func steps(_ real: String, listed: Bool) -> String {
        guard #available(macOS 27.3, *) else {
            return "Your Mac has to let Hig Code work in other apps first.\n\n1. Press Open Settings.\n2. Turn on Hig Code Terminal in the list.\n\nThen I go on by myself."
        }
        let first = listed
            ? "2. Press the ⓘ beside Hig Code Terminal.\n3. Press +, pick \(real), then Always.\n4. Press Done."
            : "2. Press +, and pick Hig Code Terminal.\n3. Press Choose Apps.\n4. In the next window press + again, pick \(real), then Always.\n5. Press Done.\n\nDon’t skip step 4. If no app is picked there, your Mac takes Hig Code off the list again."
        return "Your Mac has to let Hig Code use \(real) first. If it asks you, press Allow Until Tomorrow. If it does not ask:\n\n1. Press Open Settings.\n" + first + "\n\nThen I go on by myself."
    }
    // Shows the steps and keeps looking, so nobody has to say when it is done.
    private func getAllowed(_ mine: Int, _ hands: SkyHands, _ real: String) throws {
        try onMain(mine) { answer = nil }
        hands.askMac()
        var shown = ""
        while !hands.open {
            let text = Skydive.steps(real, listed: AXIsProcessTrusted())
            let said: Bool? = try onMain(mine) {
                let said = answer
                answer = nil
                if text != shown { ball.question(text, "Open Settings", "Ask me again") }
                return said
            }
            shown = text
            if said == true, let page = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                _ = try onMain(mine) { NSWorkspace.shared.open(page) }
            }
            if said == false { hands.askMac() }
            try rest(mine, 0.7)
        }
        try onMain(mine) { ball.busy("Thank you. Going on…") }
    }

    // Opens an app after a yes, and gets the Mac's own yes for it.
    private func open(_ mine: Int, _ name: String, _ apps: [String: URL], _ agreed: inout Set<String>) throws -> (SkyHands?, String) {
        guard let (real, url) = apps.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame }), let bundle = Bundle(url: url)?.bundleIdentifier,
              SkyRules.allowed(bundle) else { return (nil, "There is no app called that here, or Skydive is not allowed to use it. Use a name from the list.") }
        if !SkyRules.allApps && !agreed.contains(bundle) {
            guard try ask(mine, "Can I use \(real) for this?\n\n“Yes to all apps” means I won’t ask about apps again. Password apps, Terminal and System Settings stay off limits.", all: true) else { return (nil, "The person said no to using \(real). Do not ask for it again.") }
            agreed.insert(bundle)
        }
        try onMain(mine) { ball.busy("Opening \(real)…") }
        let rules = NSWorkspace.OpenConfiguration()
        rules.activates = true
        let opened = DispatchSemaphore(value: 0)
        var app: NSRunningApplication?
        NSWorkspace.shared.openApplication(at: url, configuration: rules) { running, _ in app = running; opened.signal() }
        _ = opened.wait(timeout: .now() + 20)
        guard let running = app, let real2 = running.bundleIdentifier, SkyRules.allowed(real2) else { return (nil, "\(real) did not open.") }
        let hands = SkyHands(running)
        try rest(mine, 0.8)
        if !hands.open {
            try getAllowed(mine, hands, real)
            // Settings may be in front by now, so the app is brought back.
            let back = DispatchSemaphore(value: 0)
            NSWorkspace.shared.openApplication(at: url, configuration: rules) { _, _ in back.signal() }
            _ = back.wait(timeout: .now() + 20)
            try rest(mine, 0.8)
        }
        return (hands, "\(real) is open.")
    }

    private func work(_ job: String, _ mine: Int) {
        do {
            let brain = try SkyBrain()
            do { try onMain(mine) { self.brain = brain } } catch { brain.stop(); throw error }
            defer { brain.stop() }
            let apps = Skydive.appsHere()
            var agreed = Set<String>(), hands: SkyHands?
            var news = "The job, from the person: " + job + "\n\nApps on this Mac: " + apps.keys.sorted().joined(separator: ", ") + "\n\nNo app is open for the job yet."
            for _ in 0..<SkyRules.mostSteps {
                if SkyRules.locked { throw SkyBrain.Fault(words: "Your Mac was locked, so I stopped. Ask me again when you are back.") }
                // The step is counted before it is asked for, so stopping in the
                // middle of one does not make it free.
                let more: Bool = try onMain(mine) { if empty { return false }; countStep(); return true }
                if !more { throw SkyBrain.Fault(words: Skydive.ranOut) }
                let step: [String: Any]
                do { step = try brain.next(news) } catch {
                    // No answer came, so that step costs nothing.
                    try onMain(mine) { countStep(-1) }
                    throw error
                }
                let say = String((step["say"] as? String ?? "").prefix(300)), act = step["do"] as? String ?? ""
                if act == "done" {
                    try onMain(mine) { finish(say.isEmpty ? "Done. What next?" : say) }
                    return
                }
                try onMain(mine) { ball.busy(say.isEmpty ? "Working…" : say) }
                var result = "That was not a step. Reply with one JSON object from the list of steps."
                switch act {
                case "open":
                    let (got, note) = try open(mine, step["app"] as? String ?? "", apps, &agreed)
                    if let got = got { hands = got }
                    result = note
                case "wait":
                    try rest(mine, 1.5)
                    result = "Waited."
                case "ask":
                    try onMain(mine) { words = nil; wondering = true; ball.wonder(say) }
                    try wait(mine) { words != nil }
                    let said = words ?? ""
                    try onMain(mine) { wondering = false; ball.busy("Thinking…") }
                    result = "The person answered: " + said
                case "press", "type", "enter":
                    guard let now = hands else { result = "No app is open yet. Use open first."; break }
                    let id = (step["id"] as? NSNumber)?.intValue ?? Int(step["id"] as? String ?? "") ?? 0
                    guard id >= 1, id <= now.things.count else { result = "There is no number \(id) in the newest list."; break }
                    result = try use(mine, now, now.things[id - 1], act, step)
                default: break
                }
                news = "What happened: " + result
                if let now = hands {
                    try rest(mine, 0.5)
                    if now.app.isTerminated { hands = nil; news += "\n\nThe app was closed. No app is open for the job now." } else {
                        let seen = now.look()
                        news += "\n\nIn \(now.app.localizedName ?? "the app") right now:\n" + seen
                    }
                }
                try onMain(mine) {}
            }
            try onMain(mine) { finish("That took too many steps, so I stopped. Try asking for a smaller job.") }
        } catch let fault as SkyBrain.Fault {
            DispatchQueue.main.async { if mine == self.turn { self.finish(fault.words) } }
        } catch is Stopped {
        } catch {
            DispatchQueue.main.async { if mine == self.turn { self.finish("Something went wrong. Try again.") } }
        }
    }

    private func use(_ mine: Int, _ hands: SkyHands, _ thing: SkyHands.Thing, _ act: String, _ step: [String: Any]) throws -> String {
        let name = thing.label.isEmpty ? "a button with no name" : "“\(thing.label)”", app = hands.app.localizedName ?? "the app"
        let careful = step["careful"] as? Bool ?? false
        let text = String((step["text"] as? String ?? "").prefix(5000)), replace = step["replace"] as? Bool ?? false
        var question: String?
        switch act {
        case "press":
            guard thing.press || thing.select else { return "That one cannot be pressed." }
            if careful || (!thing.select && SkyRules.needsYes(thing.label)) { question = "Press \(name) in \(app)?" }
        case "enter":
            guard thing.type else { return "That is not a text box." }
            // Return sends the message in many apps. A search is fine.
            if careful || thing.label.range(of: "search|find|address", options: [.regularExpression, .caseInsensitive]) == nil {
                question = "Press Return in \(name) in \(app)?\n\n“\(thing.value.prefix(200))”"
            }
        default:
            guard thing.type else { return "That one cannot be written in." }
            if SkyRules.secret(thing.label) { return "Skydive never writes in password, card or code boxes. The person has to do that." }
            if text.isEmpty && !replace { return "There was no text to write." }
            if careful || (replace && thing.value.count > 40) { question = (replace ? "Swap everything in " : "Write in ") + "\(name) in \(app) for this?\n\n“\(text.prefix(200))”" }
        }
        try glide(mine, thing)
        if let question = question, try !ask(mine, question) { return "The person said no to that. Do not try it again. Find another way, or use done." }
        // The last check for a Stop is together with the press itself.
        try onMain(mine) { ball.busy(String((step["say"] as? String ?? "Working…").prefix(300))) }
        lock.lock()
        let still = mine == turn
        lock.unlock()
        guard still, !SkyRules.locked else { throw Stopped() }
        switch act {
        case "press": return hands.press(thing)
        case "enter": return hands.enter(thing)
        default: return hands.type(thing, text, replace: replace)
        }
    }
}

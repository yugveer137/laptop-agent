// Hig Code: a small Mac terminal app.
//
// Each window runs a real shell on this laptop, the same as Terminal does,
// so anything typed here really runs. The window's screen is drawn by the
// xterm.js library inside a web view; this file runs the shell and passes
// text between the two.

import Cocoa
import WebKit

// One shell, joined to the app by a "pseudo terminal": the shell thinks it
// is talking to a real terminal, and the app reads and writes the other end.
final class Shell {
    private var master: Int32 = -1
    private var pid: pid_t = 0
    private var reader: DispatchSourceRead?
    private var paused = false
    var onData: ((Data) -> Void)?
    var onEnd: (() -> Void)?
    var running: Bool { pid != 0 }

    func start(cols: Int, rows: Int) -> Bool {
        var size = winsize(ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: cols), ws_xpixel: 0, ws_ypixel: 0)
        var m: Int32 = -1
        var s: Int32 = -1
        guard openpty(&m, &s, nil, nil, &size) == 0 else { return false }
        guard let name = ttyname(s) else { close(m); close(s); return false }
        let slavePath = String(cString: name)

        let home = NSHomeDirectory()
        let shellPath = ProcessInfo.processInfo.environment["SHELL"].flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil } ?? "/bin/zsh"
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "HigCode"
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        // Apps opened from the Dock get a short PATH, so the usual places for
        // tools like claude are added.
        let extra = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        let path = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        env["PATH"] = (extra.filter { !path.contains($0) } + path).joined(separator: ":")

        // The child starts its own session and opens the terminal as its
        // screen, keyboard and error output. Every other open file is closed.
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_addopen(&actions, 0, slavePath, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)
        posix_spawn_file_actions_addchdir_np(&actions, home)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attr, &allSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        // A name starting with "-" makes it a login shell, so it reads the
        // same settings Terminal's shell does.
        let shellName = "-" + (shellPath as NSString).lastPathComponent
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(shellName), nil]
        var envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        var child: pid_t = 0
        let result = posix_spawn(&child, shellPath, &actions, &attr, &argv, &envp)
        argv.forEach { free($0) }
        envp.forEach { free($0) }
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attr)
        close(s)
        guard result == 0 else { close(m); return false }

        master = m
        pid = child
        let fd = m
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue.global(qos: .userInteractive))
        source.setEventHandler { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 65536)
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                let data = Data(buffer[0..<count])
                DispatchQueue.main.async { self?.onData?(data) }
            } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                source.cancel()
            }
        }
        source.setCancelHandler { [weak self] in
            close(fd)
            var status: Int32 = 0
            waitpid(child, &status, 0)
            DispatchQueue.main.async {
                guard let self = self, self.pid == child else { return }
                self.pid = 0
                self.master = -1
                self.reader = nil
                self.paused = false
                self.onEnd?()
            }
        }
        reader = source
        source.resume()
        return true
    }

    func write(_ data: Data) {
        guard master >= 0, !data.isEmpty else { return }
        let fd = master
        DispatchQueue.global(qos: .userInteractive).async {
            data.withUnsafeBytes { raw in
                var sent = 0
                while sent < raw.count {
                    let count = Darwin.write(fd, raw.baseAddress! + sent, raw.count - sent)
                    if count > 0 { sent += count } else if errno != EINTR && errno != EAGAIN { break }
                }
            }
        }
    }

    func resize(cols: Int, rows: Int) {
        guard master >= 0, cols > 0, rows > 0 else { return }
        var size = winsize(ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: cols), ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(master, TIOCSWINSZ, &size)
    }

    // When a program prints faster than the screen can draw, reading waits.
    func pause(_ on: Bool) {
        guard let reader = reader, on != paused else { return }
        paused = on
        if on { reader.suspend() } else { reader.resume() }
    }

    // Closing the window hangs up, which ends the shell and what it runs.
    func stop() {
        guard pid != 0 else { return }
        if paused { pause(false) }
        kill(pid, SIGHUP)
    }
}

// Passes messages from the screen to its window without keeping the window
// alive after it closes.
final class Bridge: NSObject, WKScriptMessageHandler {
    weak var owner: TerminalWindow?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.userContentController(controller, didReceive: message)
    }
}

final class TerminalWindow: NSObject, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    let window: NSWindow
    private let web: WKWebView
    private let shell = Shell()
    private var waiting = Data()
    private var drawing = false
    private var size = (cols: 80, rows: 24)
    private let page: String
    var onClose: ((TerminalWindow) -> Void)?

    init(page: String) {
        self.page = page
        let config = WKWebViewConfiguration()
        let bridge = Bridge()
        config.userContentController.add(bridge, name: "hig")
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 860, height: 540), configuration: config)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 540),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        bridge.owner = self
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        window.title = "Hig Code"
        window.backgroundColor = NSColor(red: 0.106, green: 0.110, blue: 0.106, alpha: 1)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = web
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setFrameAutosaveName("HigCodeTerminal")
        if window.frame.origin == .zero { window.center() }
        shell.onData = { [weak self] data in self?.show(data) }
        shell.onEnd = { [weak self] in
            self?.show(Data("\r\n[The shell ended. Press any key to start a new one.]\r\n".utf8))
        }
        web.loadHTMLString(page, baseURL: nil)
    }

    // Only the app's own page is ever shown: nothing in the terminal can
    // send the window to another address.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let own = action.navigationType == .other && (action.request.url?.absoluteString == "about:blank")
        decisionHandler(own ? .allow : .cancel)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready", "resize":
            if let cols = body["cols"] as? Int, let rows = body["rows"] as? Int, cols > 0, rows > 0 {
                size = (cols, rows)
            }
            if type == "ready" && !shell.running { startShell() } else { shell.resize(cols: size.cols, rows: size.rows) }
        case "input":
            guard let text = body["data"] as? String else { return }
            if shell.running { shell.write(Data(text.utf8)) } else { startShell() }
        case "binary":
            guard let text = body["data"] as? String, shell.running else { return }
            shell.write(Data(text.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) }))
        default:
            break
        }
    }

    private func startShell() {
        if !shell.start(cols: size.cols, rows: size.rows) {
            show(Data("Hig Code couldn't start the shell.\r\n".utf8))
        }
    }

    // Output is handed to the screen one batch at a time.
    private func show(_ data: Data) {
        waiting.append(data)
        if waiting.count > 1_000_000 { shell.pause(true) }
        draw()
    }
    private func draw() {
        guard !drawing, !waiting.isEmpty else { return }
        drawing = true
        let batch = waiting.prefix(200_000)
        waiting.removeFirst(batch.count)
        web.evaluateJavaScript("hig.write('\(batch.base64EncodedString())')") { [weak self] _, _ in
            guard let self = self else { return }
            self.drawing = false
            if self.waiting.count < 200_000 { self.shell.pause(false) }
            self.draw()
        }
    }

    func typeIn(_ text: String) {
        if shell.running { shell.write(Data(text.utf8)) }
        web.evaluateJavaScript("hig.focus()", completionHandler: nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        window.makeFirstResponder(web)
        web.evaluateJavaScript("window.hig && hig.focus()", completionHandler: nil)
    }

    func windowWillClose(_ notification: Notification) {
        shell.onData = nil
        shell.onEnd = nil
        shell.stop()
        web.configuration.userContentController.removeScriptMessageHandler(forName: "hig")
        onClose?(self)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windows: [TerminalWindow] = []
    private var page = ""

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let url = Bundle.main.url(forResource: "term", withExtension: "html"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            page = text
        } else {
            page = "<body style='background:#1b1c1b;color:#fff;font:14px sans-serif;padding:20px'>Hig Code is missing a file. Build it again.</body>"
        }
        buildMenu()
        newWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func newWindow(_ sender: Any?) {
        let one = TerminalWindow(page: page)
        one.onClose = { [weak self] closed in self?.windows.removeAll { $0 === closed } }
        if let last = windows.last {
            let origin = last.window.frame.origin
            one.window.setFrameOrigin(NSPoint(x: origin.x + 26, y: origin.y - 26))
        }
        windows.append(one)
        one.window.makeKeyAndOrderFront(nil)
    }

    @objc func startClaude(_ sender: Any?) {
        windows.first { $0.window.isKeyWindow }?.typeIn("claude\r")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func buildMenu() {
        let main = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem()
            let menu = NSMenu(title: title)
            items.forEach { menu.addItem($0) }
            item.submenu = menu
            main.addItem(item)
        }
        func item(_ title: String, _ action: Selector?, _ key: String, target: AnyObject? = nil) -> NSMenuItem {
            let one = NSMenuItem(title: title, action: action, keyEquivalent: key)
            one.target = target
            return one
        }
        add("Hig Code", [
            item("About Hig Code", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
            .separator(),
            item("Hide Hig Code", #selector(NSApplication.hide(_:)), "h"),
            .separator(),
            item("Quit Hig Code", #selector(NSApplication.terminate(_:)), "q")
        ])
        add("Shell", [
            item("New Window", #selector(newWindow(_:)), "n", target: self),
            item("Start Claude", #selector(startClaude(_:)), "", target: self),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w")
        ])
        add("Edit", [
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a")
        ])
        add("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:)), "")
        ])
        NSApp.mainMenu = main
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()

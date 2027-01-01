// Hig Code: a small Mac terminal app.
//
// Each window runs a real shell on this laptop, the same as Terminal does,
// so anything typed here really runs. The window's screen is drawn by the
// xterm.js library inside a web view; this file runs the shell and passes
// text between the two.

import Cocoa
import WebKit
import AVFoundation
import UniformTypeIdentifiers
import CryptoKit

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

    // The program the shell is running in this terminal, if any: its
    // process id and the path of its file. Claude is preferred if there
    // are several.
    func foreground() -> (pid: pid_t, path: String)? {
        guard pid != 0 else { return nil }
        var children = [pid_t](repeating: 0, count: 64)
        let got = proc_listchildpids(pid, &children, Int32(children.count * MemoryLayout<pid_t>.size))
        var found: (pid: pid_t, path: String)?
        for child in children.prefix(Int(max(0, min(got, Int32(children.count))))) where child > 0 {
            var buffer = [CChar](repeating: 0, count: 4096)
            let length = proc_pidpath(child, &buffer, UInt32(buffer.count))
            let path = length > 0 ? String(cString: buffer) : ""
            if path.lowercased().contains("claude") { return (child, path) }
            if found == nil { found = (child, path) }
        }
        return found
    }

    // Asks that program to finish, which hands the terminal back to the
    // shell.
    func endForeground() {
        if let front = foreground() { kill(front.pid, SIGTERM) }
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

// Where pictures made inside the app are kept: ones pasted in and ones
// taken with the camera. Returns a new file name there, or nil if the folder
// can't be made.
func newPictureFile(_ kind: String, _ ending: String) -> URL? {
    guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
    let folder = support.appendingPathComponent("Hig Code Terminal/Pictures", isDirectory: true)
    let stamp = DateFormatter()
    stamp.dateFormat = "yyyy-MM-dd-HHmmss"
    do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch { return nil }
    return folder.appendingPathComponent("\(kind)-\(stamp.string(from: Date())).\(ending)")
}

// A small copy of a picture, packed as text, for showing in the window.
// Returns nil if the file isn't a picture.
func smallPicture(_ file: URL) -> String? {
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                    kCGImageSourceThumbnailMaxPixelSize: 480]
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
          let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { return nil }
    return data.base64EncodedString()
}

// The terminal's screen. Files dropped on it are handed to the window
// instead of being opened by the web view.
final class TermWebView: WKWebView {
    var onFiles: (([URL]) -> Void)?
    private func files(_ sender: NSDraggingInfo) -> [URL] {
        (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { files(sender).isEmpty ? [] : .copy }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { files(sender).isEmpty ? [] : .copy }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { !files(sender).isEmpty }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let dropped = files(sender)
        if dropped.isEmpty { return false }
        onFiles?(dropped)
        return true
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

// Laptop Agent's helper: the small program that lets the Laptop Agent web page
// send games here. install.sh, inside this app, puts it on a Mac.
enum Helper {
    static var isSetUp: Bool {
        let home = NSHomeDirectory()
        return ["/Library/LaunchAgents/com.laptopagent.page.plist", "/Library/Application Support/LaptopAgent/localhost-cert.pem"]
            .allSatisfy { FileManager.default.fileExists(atPath: home + $0) }
    }
}

final class TerminalWindow: NSObject, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    let window: NSWindow
    private let web: TermWebView
    private let shell = Shell()
    private var waiting = Data()
    private var drawing = false
    private var size = (cols: 80, rows: 24)
    private let page: String
    var onClose: ((TerminalWindow) -> Void)?
    var onOpenAgent: (() -> Void)?
    var onOpenCode: (() -> Void)?
    var onOpenCamera: ((TerminalWindow) -> Void)?
    private var watcher: Timer?
    private var claudeOn = false
    private var offersSetUp = false
    var onSetUp: (() -> Void)?
    private var showsUpdate = false
    var updateReady: (() -> Bool)?
    var onUpdate: (() -> Void)?
    // Pictures shown in the strip at the top of the window, by number.
    private var pictures: [Int: URL] = [:]
    private var nextPicture = 1
    // A command to run as soon as the shell is up, for a job from Laptop Agent.
    private var firstCommand: String?
    var idle: Bool { shell.running && shell.foreground() == nil }
    var busy: Bool { shell.running && shell.foreground() != nil }

    init(page: String, command: String? = nil) {
        firstCommand = command
        self.page = page
        let config = WKWebViewConfiguration()
        let bridge = Bridge()
        config.userContentController.add(bridge, name: "hig")
        web = TermWebView(frame: NSRect(x: 0, y: 0, width: 860, height: 540), configuration: config)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 540),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        bridge.owner = self
        web.onFiles = { [weak self] files in self?.addFiles(files) }
        web.registerForDraggedTypes([.fileURL])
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
        // Keeps the Claude button honest: it shows whether Claude is the
        // program running in this window right now.
        watcher = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            self?.checkClaude()
            self?.checkSetUp()
            self?.checkUpdate()
        }
    }

    // The Update button lights up when there is a newer Hig Code.
    private func checkUpdate() {
        let ready = updateReady?() ?? false
        if ready == showsUpdate { return }
        web.evaluateJavaScript("window.hig ? (hig.update(\(ready)), true) : false") { [weak self] done, _ in
            if done as? Bool == true { self?.showsUpdate = ready }
        }
    }
    // Words in the corner of the bar. Only ever given this file's own words.
    func note(_ text: String) {
        web.evaluateJavaScript("window.hig && hig.note('\(text)')", completionHandler: nil)
    }

    // "Set up" is on the bar only while this Mac still needs it.
    private func checkSetUp() {
        let needed = !Helper.isSetUp
        if needed == offersSetUp { return }
        web.evaluateJavaScript("window.hig ? (hig.setUp(\(needed)), true) : false") { [weak self] done, _ in
            if done as? Bool == true { self?.offersSetUp = needed }
        }
    }

    private func checkClaude() {
        let on = shell.foreground().map { $0.path.lowercased().contains("claude") } ?? false
        if on == claudeOn { return }
        claudeOn = on
        web.evaluateJavaScript("window.hig && hig.claude(\(on))", completionHandler: nil)
    }

    // Starts Claude, or, if Claude is running here, stops it and goes back
    // to the plain terminal.
    func toggleClaude() {
        if let front = shell.foreground() {
            if front.path.lowercased().contains("claude") {
                shell.endForeground()
            } else {
                web.evaluateJavaScript("hig.note('Another program is running here. Finish it first, or open a new window with ⌘N.')", completionHandler: nil)
            }
        } else {
            typeIn("claude\r")
        }
        web.evaluateJavaScript("hig.focus()", completionHandler: nil)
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
        case "claude":
            toggleClaude()
        case "picture":
            choosePictures()
        case "camera":
            onOpenCamera?(self)
        case "givePicture":
            if let file = (body["id"] as? Int).flatMap({ pictures[$0] }) { typeFiles([file]) }
        case "openPicture":
            if let file = (body["id"] as? Int).flatMap({ pictures[$0] }) { NSWorkspace.shared.open(file) }
        case "removePicture":
            if let id = body["id"] as? Int { pictures[id] = nil }
        case "agent":
            onOpenAgent?()
        case "setUp":
            onSetUp?()
        case "update":
            onUpdate?()
        case "code":
            onOpenCode?()
        default:
            break
        }
    }

    // A picture is shown as a picture, in the strip at the top of the
    // window. Nothing is typed until "Give to Claude" is pressed. Any other
    // kind of file is typed in as its path straight away.
    func addFiles(_ files: [URL]) {
        var others: [URL] = []
        for file in files {
            guard let small = smallPicture(file) else { others.append(file); continue }
            let id = nextPicture
            nextPicture += 1
            pictures[id] = file
            web.evaluateJavaScript("hig.picture(\(id), '\(small)')", completionHandler: nil)
        }
        typeFiles(others)
        window.makeKeyAndOrderFront(nil)
        web.evaluateJavaScript("hig.focus()", completionHandler: nil)
    }

    // The path of a file is how command-line programs, Claude included,
    // are given that file.
    private func typeFiles(_ files: [URL]) {
        guard shell.running, !files.isEmpty else { return }
        let typed = files.map { "'" + $0.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ") + " "
        shell.write(Data(typed.utf8))
        web.evaluateJavaScript("hig.focus()", completionHandler: nil)
    }

    func choosePictures() {
        let panel = NSOpenPanel()
        panel.title = "Add pictures"
        panel.prompt = "Add"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { [weak self] answer in
            if answer == .OK { self?.addFiles(panel.urls) }
        }
    }

    // A picture that was copied, like a screenshot, is saved as a file
    // first so there is a path to give. Returns false if nothing was added.
    func pastePictures() -> Bool {
        let board = NSPasteboard.general
        if let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty {
            addFiles(files)
            return true
        }
        guard board.string(forType: .string) == nil, let image = NSImage(pasteboard: board),
              let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]),
              let file = newPictureFile("pasted", "png") else { return false }
        do { try png.write(to: file) } catch { return false }
        addFiles([file])
        return true
    }

    private func startShell() {
        if !shell.start(cols: size.cols, rows: size.rows) {
            show(Data("Hig Code couldn't start the shell.\r\n".utf8))
        } else if let command = firstCommand {
            firstCommand = nil
            typeIn(command)
        }
    }

    // Output is handed to the screen one batch at a time.
    private func show(_ data: Data) {
        waiting.append(data)
        // Programs print when they start and stop, so this is also a good
        // moment to see whether Claude is the one running.
        checkClaude()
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
        checkClaude()
        web.evaluateJavaScript("window.hig && hig.focus()", completionHandler: nil)
    }

    func windowWillClose(_ notification: Notification) {
        watcher?.invalidate()
        shell.onData = nil
        shell.onEnd = nil
        shell.stop()
        web.configuration.userContentController.removeScriptMessageHandler(forName: "hig")
        onClose?(self)
    }
}

// The laptop brain: an AI that lives on this laptop, run by the free Ollama
// program, so Laptop Agent can answer with no key. Laptop Agent's page can't
// reach that program by itself, so it asks here and this passes the
// question on. Only Laptop Agent's own page is answered; a game running
// inside it is not.
final class BrainBridge: NSObject, WKScriptMessageHandlerWithReply {
    private static let home = "http://127.0.0.1:11434"

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame, AgentWindow.isAgent(message.frameInfo.request.url),
              let body = message.body as? [String: Any], let type = body["type"] as? String else {
            replyHandler(nil, "Not allowed")
            return
        }
        switch type {
        case "status":
            // Which AIs are downloaded, if the program is running at all.
            ask("/api/tags", nil, wait: 4) { answer in
                let models = (answer?["models"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
                replyHandler(["running": answer != nil, "models": models], nil)
            }
        case "chat":
            guard let model = body["model"] as? String, let said = body["messages"] as? [[String: Any]] else {
                replyHandler(nil, "Not a question")
                return
            }
            // Only the parts Ollama needs are passed on.
            let messages: [[String: Any]] = said.suffix(24).compactMap { one in
                guard let role = one["role"] as? String, ["system", "user", "assistant"].contains(role),
                      let content = one["content"] as? String else { return nil }
                var kept: [String: Any] = ["role": role, "content": content]
                if let images = one["images"] as? [String], !images.isEmpty { kept["images"] = Array(images.prefix(4)) }
                return kept
            }
            // A chat answer is kept short. Writing a game needs much more room.
            let long = body["long"] as? Bool == true
            let question: [String: Any] = ["model": model, "messages": messages, "stream": false,
                                           "options": ["num_predict": long ? 3500 : 600]]
            // With a number to answer to, the words are passed to the page
            // as they are written, instead of all at the end.
            if let id = body["stream"] as? Int, let web = message.webView {
                stream(question, id: id, web: web, done: replyHandler)
                return
            }
            ask("/api/chat", question, wait: long ? 900 : 300) { answer in
                let text = ((answer?["message"] as? [String: Any])?["content"] as? String) ?? ""
                let fault = answer == nil ? "offline" : (answer?["error"] as? String ?? "")
                replyHandler(["text": text, "error": fault], nil)
            }
        default:
            replyHandler(nil, "Not known")
        }
    }

    private func stream(_ question: [String: Any], id: Int, web: WKWebView, done: @escaping (Any?, String?) -> Void) {
        var body = question
        body["stream"] = true
        guard let url = URL(string: BrainBridge.home + "/api/chat"),
              let data = try? JSONSerialization.data(withJSONObject: body) else {
            done(["text": "", "error": "offline"], nil)
            return
        }
        var request = URLRequest(url: url, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        Task { @MainActor [weak web] in
            var text = ""
            var fault = ""
            do {
                let (bytes, _) = try await URLSession.shared.bytes(for: request)
                // Ollama sends one small JSON line for each few letters.
                for try await line in bytes.lines {
                    guard let packed = line.data(using: .utf8),
                          let part = (try? JSONSerialization.jsonObject(with: packed)) as? [String: Any] else { continue }
                    if let problem = part["error"] as? String { fault = problem }
                    guard let piece = (part["message"] as? [String: Any])?["content"] as? String, !piece.isEmpty else { continue }
                    text += piece
                    if let safe = try? JSONSerialization.data(withJSONObject: [piece]), let list = String(data: safe, encoding: .utf8) {
                        web?.evaluateJavaScript("window.laptopBrainPiece && window.laptopBrainPiece(\(id), \(list)[0])", completionHandler: nil)
                    }
                }
            } catch {
                if text.isEmpty { fault = "offline" }
            }
            done(["text": text, "error": fault], nil)
        }
    }

    private func ask(_ path: String, _ body: [String: Any]?, wait: TimeInterval, done: @escaping ([String: Any]?) -> Void) {
        guard let url = URL(string: BrainBridge.home + path) else { done(nil); return }
        var request = URLRequest(url: url, timeoutInterval: wait)
        if let body = body, let data = try? JSONSerialization.data(withJSONObject: body) {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = data
        }
        URLSession.shared.dataTask(with: request) { data, _, _ in
            let answer = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            DispatchQueue.main.async { done(answer) }
        }.resume()
    }
}

// A window showing one page of the Laptop Agent website: Laptop Agent
// itself, or the Hig Code editor with Laptop Agent's code in it. The page
// keeps its own login, chats, codes and key inside this app. It needs no
// shell and no Claude.
final class AgentWindow: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate {
    static let home = URL(string: "https://yugveer137.github.io/laptop-agent/")!
    static let editor = URL(string: "https://yugveer137.github.io/laptop-agent/hig-code/")!
    // Run in the editor once it has loaded: opens the Laptop Agent code if
    // it is already there, and fetches it if it isn't.
    static let showAgentCode = """
        (function () {
          var saved = Array.prototype.filter.call(document.querySelectorAll('.codes .open'), function (one) {
            return /Laptop Agent/.test(one.textContent);
          })[0];
          var load = document.getElementById('load-agent');
          if (saved) saved.click(); else if (load) load.click();
        })()
        """
    let window: NSWindow
    private let web: WKWebView
    private let whenLoaded: String?
    var onClose: (() -> Void)?

    init(title: String, url: URL, size: NSSize, name: String, whenLoaded: String? = nil) {
        self.whenLoaded = whenLoaded
        let frame = NSRect(origin: .zero, size: size)
        let config = WKWebViewConfiguration()
        config.userContentController.addScriptMessageHandler(BrainBridge(), contentWorld: .page, name: "laptopBrain")
        web = WKWebView(frame: frame, configuration: config)
        window = NSWindow(contentRect: frame,
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        web.navigationDelegate = self
        web.uiDelegate = self
        window.title = title
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = web
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setFrameAutosaveName(name)
        if window.frame.origin == .zero { window.center() }
        // Always fetched fresh, so a new version of Laptop Agent shows up as
        // soon as the window is opened again.
        web.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let script = whenLoaded, isAgent(webView.url) { webView.evaluateJavaScript(script, completionHandler: nil) }
    }

    // "Add a picture from a file" in the editor asks for a file this way.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { answer in completionHandler(answer == .OK ? panel.urls : nil) }
    }

    // The editor's own "Take a picture" may use the camera. Code being run
    // inside the editor may not: it has no address of its own, so it fails
    // this check.
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let ours = type == .camera && frame.isMainFrame && origin.protocol == "https" && origin.host == AgentWindow.home.host
        decisionHandler(ours ? .grant : .deny)
    }

    private func isAgent(_ url: URL?) -> Bool { AgentWindow.isAgent(url) }
    static func isAgent(_ url: URL?) -> Bool {
        guard let url = url else { return false }
        return url.scheme == "https" && url.host == AgentWindow.home.host && (url.path == "/laptop-agent" || url.path.hasPrefix("/laptop-agent/"))
    }
    private func openOutside(_ url: URL?) {
        if let url = url, url.scheme == "https" || url.scheme == "http" { NSWorkspace.shared.open(url) }
    }

    // The window only ever shows Laptop Agent. Any other link, like a search
    // result, opens in the normal browser.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let frame = action.targetFrame else {
            openOutside(action.request.url)
            decisionHandler(.cancel)
            return
        }
        if !frame.isMainFrame || isAgent(action.request.url) {
            decisionHandler(.allow)
        } else {
            openOutside(action.request.url)
            decisionHandler(.cancel)
        }
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        openOutside(action.request.url)
        return nil
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        webView.loadHTMLString("<body style='background:#1b1c1b;color:#f2f3f1;font:15px -apple-system,sans-serif;padding:24px;line-height:1.5'>Laptop Agent couldn't open. It needs the internet. Check the internet, then close this window and open it again.</body>", baseURL: nil)
    }
    func windowWillClose(_ notification: Notification) { onClose?() }
}

// A window showing what the laptop's camera sees, with a button that takes
// a picture. The picture is saved as a file and handed back, so the terminal
// can be given its path.
final class CameraWindow: NSObject, NSWindowDelegate, AVCapturePhotoCaptureDelegate {
    let window: NSWindow
    private let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "higcode.camera")
    private let view = NSView()
    private let label = NSTextField(labelWithString: "Starting the camera…")
    private let button = NSButton(title: "Take picture", target: nil, action: nil)
    private var ready = false
    var onPicture: ((URL) -> Void)?
    var onClose: (() -> Void)?

    override init() {
        let frame = NSRect(x: 0, y: 0, width: 640, height: 532)
        window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        let content = NSView(frame: frame)
        view.frame = NSRect(x: 0, y: 52, width: 640, height: 480)
        view.autoresizingMask = [.width, .height]
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        content.addSubview(view)
        button.frame = NSRect(x: 508, y: 10, width: 120, height: 32)
        button.autoresizingMask = [.minXMargin]
        button.bezelStyle = .rounded
        button.keyEquivalent = "\r"
        button.target = self
        button.action = #selector(take(_:))
        button.isEnabled = false
        content.addSubview(button)
        label.frame = NSRect(x: 14, y: 8, width: 484, height: 34)
        label.autoresizingMask = [.width]
        label.textColor = .secondaryLabelColor
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byWordWrapping
        content.addSubview(label)
        window.title = "Take a picture"
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = content
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setFrameAutosaveName("HigCodeCamera")
        if window.frame.origin == .zero { window.center() }

        // macOS asks the person once whether this app may use the camera.
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            start()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
                DispatchQueue.main.async { if allowed { self?.start() } else { self?.refused() } }
            }
        default:
            refused()
        }
    }

    private func refused() {
        label.stringValue = "Hig Code isn't allowed to use the camera. Turn it on in System Settings, Privacy & Security, Camera."
    }

    private func start() {
        guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input), session.canAddOutput(output) else {
            label.stringValue = "No camera was found on this laptop."
            return
        }
        session.sessionPreset = .photo
        session.addInput(input)
        session.addOutput(output)
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspect
        preview.frame = view.bounds
        preview.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(preview)
        let session = self.session
        queue.async { [weak self] in
            session.startRunning()
            DispatchQueue.main.async {
                self?.ready = true
                self?.button.isEnabled = true
                self?.label.stringValue = "Press Take picture, or the Return key."
            }
        }
    }

    @objc private func take(_ sender: Any?) {
        guard ready else { return }
        button.isEnabled = false
        output.capturePhoto(with: AVCapturePhotoSettings(), delegate: self)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let data = error == nil ? photo.fileDataRepresentation() : nil
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.button.isEnabled = true
            guard let data = data, let file = newPictureFile("camera", "jpg"), (try? data.write(to: file)) != nil else {
                self.label.stringValue = "The picture couldn't be taken. Try again."
                return
            }
            self.label.stringValue = "Picture taken. It is in the Hig Code window."
            self.onPicture?(file)
        }
    }

    func windowWillClose(_ notification: Notification) {
        let session = self.session
        queue.async { session.stopRunning() }
        onClose?()
    }
}

// Gets a newer Hig Code from the same place as the download page, and puts it
// where this one is. Nothing is changed until the new one has arrived whole
// and has been checked.
final class Updater {
    static let place = URL(string: "https://yugveer137.github.io/laptop-agent/download/")!
    static let own = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    struct Latest { let version: Int, sum: String }
    struct Fault: Error { let words: String }
    // The newer version, once one has been seen.
    private(set) var newer: Latest?
    private let session: URLSession = {
        let rules = URLSessionConfiguration.ephemeral
        rules.requestCachePolicy = .reloadIgnoringLocalCacheData
        rules.timeoutIntervalForRequest = 20
        return URLSession(configuration: rules)
    }()

    private func get(_ name: String, _ query: String, done: @escaping (Data?) -> Void) {
        var parts = URLComponents(url: Updater.place.appendingPathComponent(name), resolvingAgainstBaseURL: false)!
        parts.query = query
        session.dataTask(with: parts.url!) { data, answer, _ in
            let good = (answer as? HTTPURLResponse)?.statusCode == 200
            DispatchQueue.main.async { done(good ? data : nil) }
        }.resume()
    }

    // Settles with false when the web could not be asked.
    func look(done: @escaping (Bool) -> Void) {
        get("version.json", "t=\(Int(Date().timeIntervalSince1970))") { [weak self] data in
            guard let data = data, let said = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let version = said["version"] as? Int, let sum = said["sha256"] as? String else { done(false); return }
            self?.newer = version > Updater.own ? Latest(version: version, sum: sum) : nil
            done(true)
        }
    }

    // Fetches the newer version and swaps it in. stillFine is asked at the
    // last moment, since a game may have started during the download.
    func install(_ latest: Latest, stillFine: @escaping () -> Bool, done: @escaping (Fault?) -> Void) {
        let app = Bundle.main.bundleURL, files = FileManager.default
        if app.path.contains("/AppTranslocation/") {
            done(Fault(words: "Quit Hig Code, drag it into your Applications folder, open it from there, and press Update again."))
            return
        }
        guard files.isWritableFile(atPath: app.path), files.isWritableFile(atPath: app.deletingLastPathComponent().path) else {
            done(Fault(words: "This Mac doesn't let you change the folder Hig Code is in. Move Hig Code to a folder of your own, or ask the owner of this Mac."))
            return
        }
        get("Hig-Code-Terminal.zip", "v=\(latest.version)") { data in
            guard let data = data else {
                done(Fault(words: "The new version couldn't be downloaded. Check the internet and try again."))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                var room: URL?
                func end(_ fault: Fault?) {
                    if let room = room { try? files.removeItem(at: room) }
                    DispatchQueue.main.async { done(fault) }
                }
                do {
                    let sum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    guard sum == latest.sum.lowercased() else {
                        throw Fault(words: "The download didn't arrive whole. A new version may be on its way right now. Try again in 10 minutes.")
                    }
                    let folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
                    room = folder
                    let zip = folder.appendingPathComponent("new.zip"), out = folder.appendingPathComponent("new")
                    try data.write(to: zip)
                    let fresh = out.appendingPathComponent("Hig Code Terminal.app")
                    guard Updater.run("/usr/bin/ditto", ["-x", "-k", zip.path, out.path]),
                          Updater.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", fresh.path]),
                          let about = NSDictionary(contentsOf: fresh.appendingPathComponent("Contents/Info.plist")),
                          about["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
                          about["CFBundleVersion"] as? String == String(latest.version) else {
                        throw Fault(words: "The new version didn't pass its check, so it was not put in. Your Hig Code is unchanged.")
                    }
                    guard DispatchQueue.main.sync(execute: stillFine) else {
                        throw Fault(words: "Laptop Agent started making a game here. Press Update again when it is done.")
                    }
                    _ = try files.replaceItemAt(app, withItemAt: fresh, options: .usingNewMetadataOnly)
                    end(nil)
                } catch let fault as Fault {
                    end(fault)
                } catch {
                    end(Fault(words: "Your Mac stopped the new version from being put in. If it asks about Hig Code changing apps, allow it and press Update again."))
                }
            }
        }
    }

    private static func run(_ program: String, _ words: [String]) -> Bool {
        let one = Process()
        one.executableURL = URL(fileURLWithPath: program)
        one.arguments = words
        one.standardOutput = FileHandle.nullDevice
        one.standardError = FileHandle.nullDevice
        guard (try? one.run()) != nil else { return false }
        one.waitUntilExit()
        return one.terminationStatus == 0
    }

    // Opens Hig Code again as soon as this one has quit.
    static func openAgain() {
        let one = Process()
        one.executableURL = URL(fileURLWithPath: "/bin/sh")
        one.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$2\"", "sh",
                         String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        try? one.run()
        NSApp.terminate(nil)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windows: [TerminalWindow] = []
    private var agent: AgentWindow?
    private var code: AgentWindow?
    private var camera: CameraWindow?
    private var page = ""
    private var ready = false
    private var jobs: [String] = []
    private weak var jobWindow: TerminalWindow?
    private var jobGiven = Date.distantPast
    private let updater = Updater()
    private var updating = false
    private var sky: Skydive?
    private var skyAsked = false
    private var skyGrant: Skydive.Grant?
    private var making: Bool { jobWindow?.busy == true || Date().timeIntervalSince(jobGiven) < 3 }

    // Laptop Agent's helper hands over a job by opening its ticket file
    // with this app. Only a ticket in the helper's own folder counts, and
    // all it can start is the job program that is inside this app.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            let folder = url.standardizedFileURL.deletingLastPathComponent()
            let home = NSHomeDirectory() + "/Library/Application Support/LaptopAgent/jobs"
            guard folder.deletingLastPathComponent().path == home,
                  folder.lastPathComponent.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil else { continue }
            if url.lastPathComponent == "build.higjob" { jobs.append(folder.path) }
            // The Skydive button. This only opens the ball and says how many
            // steps the token bar allows. The job is typed to the ball itself.
            if url.lastPathComponent == "skydive.higjob" {
                skyGrant = nil
                if let data = try? Data(contentsOf: folder.appendingPathComponent("request.json")),
                   let said = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let share = said["share"] as? Double {
                    if let steps = said["steps"] as? Int {
                        skyGrant = Skydive.Grant(id: folder.lastPathComponent, steps: max(0, steps), share: share)
                    } else if said["steps"] is NSNull {
                        skyGrant = Skydive.Grant(id: folder.lastPathComponent, steps: nil, share: share)
                    }
                }
                try? FileManager.default.createDirectory(at: folder.appendingPathComponent("taken"), withIntermediateDirectories: false)
                skyAsked = true
            }
        }
        if ready { startJobs(); if skyAsked { openSky() } }
    }
    private func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private func startJobs() {
        guard let program = Bundle.main.url(forResource: "job", withExtension: "py")?.path else { return }
        for folder in jobs {
            let command = "clear; /usr/bin/python3 \(quoted(program)) \(quoted(folder))\r"
            // The same window is used again when its last job is finished. One
            // that was handed a job just now may not look busy yet.
            let justGiven = Date().timeIntervalSince(jobGiven) < 3
            jobGiven = Date()
            if let open = jobWindow, open.idle, !justGiven {
                open.typeIn(command)
                open.window.orderFrontRegardless()
            } else {
                jobWindow = addWindow(command: command)
                jobWindow?.window.title = "Hig Code: building for Laptop Agent"
                jobWindow?.window.orderFrontRegardless()
            }
        }
        jobs = []
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let url = Bundle.main.url(forResource: "term", withExtension: "html"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            page = text
        } else {
            page = "<body style='background:#1b1c1b;color:#fff;font:14px sans-serif;padding:20px'>Hig Code is missing a file. Build it again.</body>"
        }
        buildMenu()
        ready = true
        // Looks for a newer version now and every hour it stays open.
        updater.look { _ in }
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in self?.updater.look { _ in } }
        refreshHelper()
        // Opened for a job: just the job's window, and the browser stays in use.
        if skyAsked { openSky(); startJobs(); return }
        if !jobs.isEmpty { startJobs(); return }
        newWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        if UserDefaults.standard.integer(forKey: "updatedTo") == Updater.own {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.noteAll("Updated. You have the newest Hig Code.")
            }
        }
        UserDefaults.standard.removeObject(forKey: "updatedTo")
        // The first time on a new Mac it offers the set-up by itself. After a
        // "Not now" it waits for the Set up button.
        if !Helper.isSetUp && !UserDefaults.standard.bool(forKey: "setUpOffered") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.setUp(nil) }
        }
    }

    // After an update the helper on this Mac may be older than the one in
    // here. install.sh looks, and swaps it if so. No questions are needed.
    private func refreshHelper() {
        guard Helper.isSetUp, let program = Bundle.main.url(forResource: "install", withExtension: "sh")?.path else { return }
        let one = Process()
        one.executableURL = URL(fileURLWithPath: "/bin/bash")
        one.arguments = [program, "refresh"]
        one.standardOutput = FileHandle.nullDevice
        one.standardError = FileHandle.nullDevice
        try? one.run()
    }

    private func noteAll(_ text: String) { windows.forEach { $0.note(text) } }
    private func tell(_ title: String, _ text: String) {
        let box = NSAlert()
        box.messageText = title
        box.informativeText = text
        box.runModal()
    }

    // The Update button: looks, and if there is a newer Hig Code, gets it,
    // puts it in and opens it again.
    @objc func update(_ sender: Any?) {
        if updating { return }
        updating = true
        noteAll("Looking for a newer Hig Code…")
        updater.look { [weak self] reached in
            guard let self = self else { return }
            guard reached else {
                self.updating = false
                self.noteAll("Could not look for updates. Check the internet.")
                return
            }
            guard let latest = self.updater.newer else {
                self.updating = false
                self.noteAll("You have the newest Hig Code.")
                return
            }
            self.putIn(latest)
        }
    }
    private func putIn(_ latest: Updater.Latest) {
        func stop(_ note: String) { updating = false; noteAll(note) }
        if making {
            stop("Update ready")
            tell("A game is being made right now", "Press Update again when it is done.")
            return
        }
        if windows.contains(where: { $0.busy }) || agent != nil || code != nil || sky?.working == true {
            let box = NSAlert()
            box.messageText = "Update Hig Code now?"
            box.informativeText = "Hig Code closes and opens again. Anything still running in its windows stops, like Claude or an answer Laptop Agent is working on in here."
            box.addButton(withTitle: "Update")
            box.addButton(withTitle: "Not now")
            guard box.runModal() == .alertFirstButtonReturn else { stop("Update ready"); return }
        }
        noteAll("Getting the new Hig Code…")
        updater.install(latest, stillFine: { [weak self] in self?.making == false }) { [weak self] fault in
            if let fault = fault {
                stop("Not updated")
                self?.tell("Hig Code was not updated", fault.words)
                return
            }
            UserDefaults.standard.set(latest.version, forKey: "updatedTo")
            Updater.openAgain()
        }
    }

    // Says what will happen first, and does nothing without a yes. The work
    // itself is done by install.sh in a window, where it can be read.
    @objc func setUp(_ sender: Any?) {
        UserDefaults.standard.set(true, forKey: "setUpOffered")
        let box = NSAlert()
        box.messageText = "Let Laptop Agent make games on this Mac?"
        box.informativeText = """
        You ask Laptop Agent for a game, and Hig Code opens a window and writes the code. It uses an AI on your own Mac: Ollama, which is free, or Claude Code with your own login. You need one of the two.

        Setting up puts a small helper on this Mac that starts when you log in. Only this Mac can reach it, and it only answers Laptop Agent. Your Mac will ask for your password or Touch ID, to trust a certificate made here for it.

        You can take it off again from the Shell menu.
        """
        box.addButton(withTitle: "Set up")
        box.addButton(withTitle: "Not now")
        if box.runModal() == .alertFirstButtonReturn { runSetUp("") }
    }
    @objc func removeSetUp(_ sender: Any?) {
        let box = NSAlert()
        box.messageText = "Take Laptop Agent's helper off this Mac?"
        box.informativeText = "Laptop Agent won't be able to send games to Hig Code here any more. Your chats and games stay. You can set it up again later."
        box.addButton(withTitle: "Cancel")
        box.addButton(withTitle: "Take it off")
        if box.runModal() == .alertSecondButtonReturn { runSetUp(" remove") }
    }
    private func runSetUp(_ extra: String) {
        guard let program = Bundle.main.url(forResource: "install", withExtension: "sh")?.path else { return }
        let command = "clear; /bin/bash \(quoted(program))\(extra)\r"
        // An empty window already on the screen is used before a new one.
        if let open = windows.first(where: { $0.window.isKeyWindow }) ?? windows.last, open.idle, open !== jobWindow {
            open.typeIn(command)
            open.window.makeKeyAndOrderFront(nil)
        } else {
            addWindow(command: command).window.makeKeyAndOrderFront(nil)
        }
    }

    // The Skydive ball (see skydive.swift).
    private func openSky() {
        skyAsked = false
        if sky == nil {
            let one = Skydive()
            one.onClose = { [weak self] in
                guard let self = self else { return }
                self.sky = nil
                // Opened only for the ball: then nothing is left to keep open.
                if self.windows.isEmpty && self.agent == nil && self.code == nil && self.camera == nil { NSApp.terminate(nil) }
            }
            sky = one
        }
        sky?.allow(skyGrant)
        sky?.show()
    }
    @objc func newWindow(_ sender: Any?) {
        addWindow(command: nil).window.makeKeyAndOrderFront(nil)
    }
    @discardableResult
    private func addWindow(command: String?) -> TerminalWindow {
        let one = TerminalWindow(page: page, command: command)
        one.onClose = { [weak self] closed in self?.windows.removeAll { $0 === closed } }
        one.onOpenAgent = { [weak self] in self?.openAgent(nil) }
        one.onOpenCode = { [weak self] in self?.openCode(nil) }
        one.onSetUp = { [weak self] in self?.setUp(nil) }
        one.onUpdate = { [weak self] in self?.update(nil) }
        one.updateReady = { [weak self] in self?.updater.newer != nil }
        one.onOpenCamera = { [weak self] term in self?.openCamera(for: term) }
        if let last = windows.last {
            let origin = last.window.frame.origin
            one.window.setFrameOrigin(NSPoint(x: origin.x + 26, y: origin.y - 26))
        }
        windows.append(one)
        return one
    }

    @objc func startClaude(_ sender: Any?) {
        (windows.first { $0.window.isKeyWindow } ?? windows.last)?.toggleClaude()
    }

    @objc func openAgent(_ sender: Any?) {
        if agent == nil {
            let one = AgentWindow(title: "Laptop Agent", url: AgentWindow.home, size: NSSize(width: 560, height: 760),
                                  name: "HigCodeLaptopAgent")
            one.onClose = { [weak self] in self?.agent = nil }
            agent = one
        }
        agent?.window.makeKeyAndOrderFront(nil)
    }

    // Laptop Agent's code, in the Hig Code editor, to read and change.
    @objc func openCode(_ sender: Any?) {
        if code == nil {
            let one = AgentWindow(title: "Laptop Agent code", url: AgentWindow.editor, size: NSSize(width: 1180, height: 780),
                                  name: "HigCodeLaptopAgentCode", whenLoaded: AgentWindow.showAgentCode)
            one.onClose = { [weak self] in self?.code = nil }
            code = one
        }
        code?.window.makeKeyAndOrderFront(nil)
    }

    // The camera window. A picture taken there goes to the terminal window
    // that asked for it.
    func openCamera(for term: TerminalWindow) {
        if camera == nil {
            let one = CameraWindow()
            one.onClose = { [weak self] in self?.camera = nil }
            camera = one
        }
        camera?.onPicture = { [weak term] file in term?.addFiles([file]) }
        camera?.window.makeKeyAndOrderFront(nil)
    }

    @objc func takePicture(_ sender: Any?) {
        if let term = windows.first(where: { $0.window.isKeyWindow }) ?? windows.last { openCamera(for: term) }
    }

    @objc func addPicture(_ sender: Any?) {
        windows.first { $0.window.isKeyWindow }?.choosePictures()
    }

    // Paste puts text in as text. A copied picture or file goes into the
    // terminal as its path instead.
    @objc func smartPaste(_ sender: Any?) {
        if let term = windows.first(where: { $0.window.isKeyWindow }), term.pastePictures() { return }
        NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: sender)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { sky == nil }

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
            item("Update Hig Code…", #selector(update(_:)), "", target: self),
            .separator(),
            item("Hide Hig Code", #selector(NSApplication.hide(_:)), "h"),
            .separator(),
            item("Quit Hig Code", #selector(NSApplication.terminate(_:)), "q")
        ])
        add("Shell", [
            item("New Window", #selector(newWindow(_:)), "n", target: self),
            item("Start or Stop Claude", #selector(startClaude(_:)), "", target: self),
            item("Add Picture…", #selector(addPicture(_:)), "o", target: self),
            item("Take Picture…", #selector(takePicture(_:)), "p", target: self),
            item("Open Laptop Agent", #selector(openAgent(_:)), "l", target: self),
            item("Open Laptop Agent Code", #selector(openCode(_:)), "e", target: self),
            .separator(),
            item("Set Up Laptop Agent on This Mac…", #selector(setUp(_:)), "", target: self),
            item("Take Laptop Agent's Helper Off…", #selector(removeSetUp(_:)), "", target: self),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w")
        ])
        add("Edit", [
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(smartPaste(_:)), "v", target: self),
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

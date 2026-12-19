import AppKit
import PDFKit
import Quartz

let openNote = Notification.Name("peek.open")
let pidPath = NSTemporaryDirectory() + "peek.pid"

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())
let newInstance = args.contains("-n")
args.removeAll { $0 == "-n" }
guard args.count == 1 else { fail("usage: peek [-n] <file>") }
let url = URL(fileURLWithPath: args[0]).standardizedFileURL
guard FileManager.default.fileExists(atPath: url.path) else { fail("peek: no such file: \(args[0])") }

func runningPrimary() -> Bool {
    guard let s = try? String(contentsOfFile: pidPath, encoding: .utf8),
          let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
    return kill(pid, 0) == 0
}

// Parent: hand off to a running instance, or spawn a detached child and return to the shell.
if ProcessInfo.processInfo.environment["PEEK_CHILD"] == nil {
    if !newInstance && runningPrimary() {
        DistributedNotificationCenter.default().postNotificationName(
            openNote, object: url.path, userInfo: nil, deliverImmediately: true)
        exit(0)
    }
    setenv("PEEK_CHILD", "1", 1)
    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    for fd in Int32(0)...2 {
        posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0)
    }
    let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
    // Build with append rather than `+`/array literals: a Swift optimizer bug in some
    // toolchains miscompiles `[String] + (cond ? ["-n"] : [])` and corrupts the strings.
    var argv = [exe]
    if newInstance { argv.append("-n") }
    argv.append(url.path)
    var cargv: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
    cargv.append(nil)
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, exe, &actions, &attr, &cargv, environ)
    if rc != 0 { fail("peek: spawn failed: \(String(cString: strerror(rc)))") }
    exit(0)
}

// Child: the actual viewer.
let primary = !newInstance
if primary { try? "\(getpid())".write(toFile: pidPath, atomically: true, encoding: .utf8) }

@MainActor final class Viewer: NSObject, NSApplicationDelegate {
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
        styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
        backing: .buffered, defer: false)
    let preview = QLPreviewView(frame: .zero, style: .normal)!
    let pdfView = PDFView()
    var current: URL?
    var watcher: DispatchSourceFileSystemObject?
    var reloadPending = false
    var loadedStamp: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(b)?.isHidden = true
        }
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        preview.autoresizingMask = [.width, .height]
        pdfView.autoresizingMask = [.width, .height]
        pdfView.autoScales = true
        show(url)
        window.center()

        if primary {
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(open(_:)), name: openNote, object: nil)
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            let cmd = e.modifierFlags.contains(.command)
            let c = e.charactersIgnoringModifiers ?? ""
            if e.keyCode == 53 || (!cmd && c == "q") || (cmd && (c == "w" || c == "q")) {
                MainActor.assumeIsolated { NSApp.terminate(nil) }
                return nil
            }
            return e
        }
    }

    @objc func open(_ n: Notification) {
        guard let path = n.object as? String else { return }
        show(URL(fileURLWithPath: path))
    }

    func isPDF(_ u: URL) -> Bool { u.pathExtension.lowercased() == "pdf" }

    // Read the whole file into memory: PDFKit otherwise pulls pages lazily from disk,
    // and typst rewrites the file in place, leaving pages blank or flickering.
    func loadPDF(_ u: URL) -> PDFDocument? {
        guard let data = try? Data(contentsOf: u), let doc = PDFDocument(data: data), doc.pageCount > 0 else { return nil }
        return doc
    }

    // mtime + size, so events that don't change content (or repeat) don't re-render.
    func stamp(_ u: URL) -> String? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: u.path) else { return nil }
        return "\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)-\(a[.size] as? Int ?? 0)"
    }

    func show(_ u: URL) {
        current = u
        loadedStamp = stamp(u)
        if isPDF(u) {
            window.contentView = pdfView
            pdfView.document = loadPDF(u)
        } else {
            window.contentView = preview
            preview.previewItem = u as NSURL
        }
        watch(u)
        window.title = u.lastPathComponent
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        // macOS won't let a bare process steal focus; ask yabai to do it.
        let id = window.windowNumber
        DispatchQueue.global().async {
            _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/env"), arguments: ["yabai", "-m", "window", "--focus", "\(id)"])
        }
    }

    // kqueue vnode watch: no polling, the kernel wakes us only when the file changes.
    func watch(_ u: URL, retries: Int = 20) {
        watcher?.cancel()
        watcher = nil
        let fd = Darwin.open(u.path, O_EVTONLY)
        guard fd >= 0 else {
            // File is briefly missing during an atomic replace; try again shortly.
            if retries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    MainActor.assumeIsolated { if self.current == u { self.watch(u, retries: retries - 1) } }
                }
            }
            return
        }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename], queue: .main)
        src.setEventHandler {
            MainActor.assumeIsolated {
                if !src.data.isDisjoint(with: [.delete, .rename]) {
                    // Inode replaced: re-attach to whatever now lives at the path.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        MainActor.assumeIsolated { if self.current == u { self.watch(u) } }
                    }
                }
                self.scheduleReload()
            }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        watcher = src
    }

    // Coalesce bursts of write events (truncate + several writes) into one render.
    func scheduleReload() {
        guard !reloadPending else { return }
        reloadPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            MainActor.assumeIsolated {
                self.reloadPending = false
                self.reload()
            }
        }
    }

    // Refresh in place without raising the window, so the editor keeps focus.
    func reload() {
        guard let u = current else { return }
        let st = stamp(u)
        guard st != loadedStamp else { return }
        if isPDF(u) {
            // A half-written PDF fails to parse; the next write event retries.
            guard let doc = loadPDF(u) else { return }
            let dest = pdfView.currentDestination
            let idx = dest?.page.flatMap { pdfView.document?.index(for: $0) } ?? 0
            let point = dest?.point ?? .zero
            let scale = pdfView.scaleFactor
            let auto = pdfView.autoScales
            pdfView.document = doc
            if !auto { pdfView.scaleFactor = scale }
            if let page = doc.page(at: min(idx, doc.pageCount - 1)) {
                pdfView.go(to: PDFDestination(page: page, at: point))
            }
        } else {
            preview.previewItem = nil
            preview.previewItem = u as NSURL
        }
        loadedStamp = st
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        if primary, (try? String(contentsOfFile: pidPath, encoding: .utf8)) == "\(getpid())" {
            unlink(pidPath)
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let viewer = Viewer()
    app.delegate = viewer
    app.setActivationPolicy(.regular)
    withExtendedLifetime(viewer) { app.run() }
}

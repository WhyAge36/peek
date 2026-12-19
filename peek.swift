import AppKit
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
    let argv = [exe] + (newInstance ? ["-n"] : []) + [url.path]
    var cargv = argv.map { strdup($0) } + [nil]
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(b)?.isHidden = true
        }
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        preview.autoresizingMask = [.width, .height]
        window.contentView = preview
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

    func show(_ u: URL) {
        preview.previewItem = u as NSURL
        window.title = u.lastPathComponent
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        // macOS won't let a bare process steal focus; ask yabai to do it.
        let id = window.windowNumber
        DispatchQueue.global().async {
            _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/env"), arguments: ["yabai", "-m", "window", "--focus", "\(id)"])
        }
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

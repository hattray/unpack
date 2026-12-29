import AppKit
import UniformTypeIdentifiers

// Unpack: double-click an archive, get its contents next to it.
// The extraction itself is done by /usr/bin/bsdtar, which ships with macOS.

enum UnpackError: Error {
    case needsPassword
    case cancelled
    case failed(String)
}

final class Extractor {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if let p = process, p.isRunning { p.terminate() }
    }

    /// Extracts into a hidden staging folder first, so a failure never leaves a half-finished result.
    func extract(_ archive: URL, password: String? = nil) throws -> URL {
        let fm = FileManager.default
        let parent = archive.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".unpack-\(UUID().uuidString)")
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        } catch {
            throw UnpackError.failed("Unpack can't write to the folder “\(parent.lastPathComponent)”.\n\n\(error.localizedDescription)")
        }
        defer { try? fm.removeItem(at: staging) }

        try runTar(archive, into: staging, password: password)

        // Finder metadata that has no use once extracted.
        try? fm.removeItem(at: staging.appendingPathComponent("__MACOSX"))
        copyQuarantine(from: archive, to: staging)

        let items = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != ".DS_Store" }
        guard !items.isEmpty else { throw UnpackError.failed("The archive is empty.") }

        // One top-level item: put it beside the archive. Several: wrap them in a folder.
        if items.count == 1 {
            let target = freeName(items[0].lastPathComponent, in: parent)
            try fm.moveItem(at: items[0], to: target)
            return target
        }
        let target = freeName(baseName(archive), in: parent)
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        for item in items {
            try fm.moveItem(at: item, to: target.appendingPathComponent(item.lastPathComponent))
        }
        return target
    }

    private func runTar(_ archive: URL, into dir: URL, password: String?) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar")
        var args = ["-x", "-f", archive.path, "-C", dir.path]
        if let password { args += ["--passphrase", password] }
        p.arguments = args
        // Apps launched from Finder have no locale, which would garble non-English file names.
        p.environment = ["LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8", "PATH": "/usr/bin:/bin"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardError = pipe

        lock.lock()
        if cancelled { lock.unlock(); throw UnpackError.cancelled }
        do { try p.run() } catch { lock.unlock(); throw error }
        process = p
        lock.unlock()

        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()

        lock.lock(); let wasCancelled = cancelled; lock.unlock()
        if wasCancelled { throw UnpackError.cancelled }
        guard p.terminationStatus != 0 else { return }

        let text = output.lowercased()
        let ext = archive.pathExtension.lowercased()
        if text.contains("passphrase") { throw UnpackError.needsPassword }
        if text.contains("encrypt") {
            throw UnpackError.failed("This \(ext.uppercased()) file is password-protected. Unpack can open password-protected ZIP files, but not \(ext.uppercased()) ones.")
        }
        if archive.lastPathComponent.range(of: #"\.part\d+\.rar$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            throw UnpackError.failed("This is one piece of a RAR split into several files, which Unpack can't open.")
        }
        throw UnpackError.failed("The file may be damaged, incomplete or in an unsupported format.\n\n" + String(output.suffix(500)))
    }

    /// Keeps macOS's "downloaded from the internet" mark, so Gatekeeper still checks extracted apps.
    private func copyQuarantine(from archive: URL, to dir: URL) {
        let key = "com.apple.quarantine"
        let size = getxattr(archive.path, key, nil, 0, 0, 0)
        guard size > 0 else { return }
        var value = [UInt8](repeating: 0, count: size)
        guard getxattr(archive.path, key, &value, size, 0, 0) == size else { return }
        guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return }
        for case let url as URL in walker {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { continue }
            if setxattr(url.path, key, value, size, 0, XATTR_NOFOLLOW) != 0 {
                // Read-only file: make it writable for a moment.
                chmod(url.path, (info.st_mode & 0o7777) | S_IWUSR)
                setxattr(url.path, key, value, size, 0, XATTR_NOFOLLOW)
                chmod(url.path, info.st_mode & 0o7777)
            }
        }
    }

    private func baseName(_ url: URL) -> String {
        let name = url.deletingPathExtension()
        return name.pathExtension.lowercased() == "tar" ? name.deletingPathExtension().lastPathComponent : name.lastPathComponent
    }

    /// Never overwrites: "Photos", then "Photos 2", "Photos 3"...
    private func freeName(_ name: String, in dir: URL) -> URL {
        let ns = name as NSString
        var candidate = dir.appendingPathComponent(name)
        var n = 2
        while (try? FileManager.default.attributesOfItem(atPath: candidate.path)) != nil {
            let ext = ns.pathExtension
            candidate = dir.appendingPathComponent(ext.isEmpty ? "\(name) \(n)" : "\(ns.deletingPathExtension) \(n).\(ext)")
            n += 1
        }
        return candidate
    }
}

/// A lone compressed file (notes.txt.gz) isn't an archive; Apple's Archive Utility handles those.
func isSingleCompressedFile(_ url: URL) -> Bool {
    ["gz", "bz2", "xz"].contains(url.pathExtension.lowercased())
        && url.deletingPathExtension().pathExtension.lowercased() != "tar"
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var queue: [URL] = []
    private var results: [URL] = []
    private var busy = false
    private var current: Extractor?
    private var window: NSWindow?
    private let label = NSTextField(labelWithString: "")

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.servicesProvider = self
        // True only when the app itself was opened, rather than a file or the right-click item.
        if note.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool == true, queue.isEmpty {
            let panel = NSOpenPanel()
            panel.message = "Choose archives to extract"
            panel.prompt = "Extract"
            panel.allowsMultipleSelection = true
            NSApp.activate(ignoringOtherApps: true)
            if panel.runModal() == .OK { add(panel.urls) } else { NSApp.terminate(nil) }
        }
    }

    func application(_ app: NSApplication, open urls: [URL]) { add(urls) }

    @objc func extractFiles(_ board: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        add(board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
    }

    private func add(_ urls: [URL]) {
        queue += urls
        if !busy { next() }
    }

    private func next(password: String? = nil) {
        guard let url = queue.first else { return finish() }
        busy = true
        if isSingleCompressedFile(url) {
            let utility = URL(fileURLWithPath: "/System/Library/CoreServices/Applications/Archive Utility.app")
            NSWorkspace.shared.open([url], withApplicationAt: utility, configuration: .init()) { _, _ in
                DispatchQueue.main.async { self.queue.removeFirst(); self.next() }
            }
            return
        }
        let job = Extractor()
        current = job
        label.stringValue = "Extracting “\(url.lastPathComponent)”…"
        // Small archives finish instantly, so only show progress when there's a wait.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { if self.current === job { self.showProgress() } }

        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try job.extract(url, password: password) }
            DispatchQueue.main.async { self.handle(result, url, triedPassword: password != nil) }
        }
    }

    private func handle(_ result: Result<URL, Error>, _ url: URL, triedPassword: Bool) {
        current = nil
        switch result {
        case .success(let output):
            results.append(output)
        case .failure(UnpackError.needsPassword):
            window?.orderOut(nil)
            if let password = askPassword(url, retry: triedPassword) { return next(password: password) }
        case .failure(UnpackError.cancelled):
            break
        case .failure(let error):
            window?.orderOut(nil)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Couldn't extract “\(url.lastPathComponent)”"
            if case UnpackError.failed(let why) = error { alert.informativeText = why }
            else { alert.informativeText = error.localizedDescription }
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        queue.removeFirst()
        next()
    }

    private func finish() {
        busy = false
        window?.orderOut(nil)
        if !results.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(results) }
        results = []
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if !self.busy { NSApp.terminate(nil) } }
    }

    private func askPassword(_ url: URL, retry: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = retry ? "That password didn't work" : "“\(url.lastPathComponent)” needs a password"
        alert.addButton(withTitle: "Extract")
        alert.addButton(withTitle: "Cancel")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 230, height: 24))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return nil }
        return field.stringValue
    }

    private func showProgress() {
        if window == nil {
            let bar = NSProgressIndicator()
            bar.isIndeterminate = true
            bar.startAnimation(nil)
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let stack = NSStackView(views: [label, bar, NSButton(title: "Cancel", target: self, action: #selector(cancel))])
            stack.orientation = .vertical
            stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 110), styleMask: [.titled], backing: .buffered, defer: false)
            w.title = "Unpack"
            w.isReleasedWhenClosed = false
            w.contentView = stack
            stack.widthAnchor.constraint(equalToConstant: 360).isActive = true
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func cancel() { current?.cancel() }
}

// Command-line modes, used by build.sh and test.sh.
let args = CommandLine.arguments
if args.count >= 3, args[1] == "--extract" {
    do {
        print(try Extractor().extract(URL(fileURLWithPath: args[2]), password: args.count > 3 ? args[3] : nil).path)
        exit(0)
    } catch { print("ERROR \(error)"); exit(1) }
}
if args.count >= 2, args[1] == "--make-default" {
    Task {
        for ext in ["zip", "rar", "7z", "tar", "tgz", "tbz2", "txz"] {
            guard let type = UTType(filenameExtension: ext) else { print("\(ext): unknown type"); continue }
            do {
                try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: type)
                print("\(ext): ok")
            } catch { print("\(ext): \(error.localizedDescription)") }
        }
        exit(0)
    }
    RunLoop.main.run()
}

let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApp.setActivationPolicy(.accessory)
NSApp.run()

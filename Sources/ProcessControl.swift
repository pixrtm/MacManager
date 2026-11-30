import SwiftUI
import AppKit
import Darwin

// MARK: - Targets and actions

/// Well-known system services that get an extra warning before they are paused or killed.
private let criticalProcessNames: Set<String> = [
    "launchd", "kernel_task", "WindowServer", "loginwindow", "opendirectoryd",
    "configd", "logd", "coreaudiod", "bluetoothd", "powerd", "securityd",
    "distnoted", "cfprefsd", "UserEventAgent", "mds", "mds_stores", "syslogd"
]

/// A process the user can act on. Built from a `ProcRow` or from a grouped row.
struct ProcTarget: Hashable {
    let pid: Int32
    let name: String
    let path: String
    let uid: UInt32
    let paused: Bool
    let bundleURL: URL?

    /// Processes owned by root and well-known system services need an extra warning.
    var isSystem: Bool {
        uid == 0 || criticalProcessNames.contains(name)
    }
}

enum ProcAction {
    case pause, resume, quit, forceQuit, relaunch
}

struct Prompt: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirm: String
    var destructive = false
    let action: () -> Void
}

/// Everything needed to start a command-line process again after it was stopped.
private struct LaunchSpec {
    let executable: String
    let arguments: [String]
    let directory: String?
}

// MARK: - Controller

@MainActor
final class ProcessController: ObservableObject {
    @Published var prompt: Prompt?
    @Published var message: String?

    private var messageToken = 0

    // MARK: Public entry points

    func perform(_ action: ProcAction, on targets: [ProcTarget]) {
        let me = getpid()
        var list = targets.filter { $0.pid > 1 }
        if list.contains(where: { $0.pid == me }) {
            list.removeAll { $0.pid == me }
            toast("MacManager cannot control its own process.")
        }
        guard !list.isEmpty else {
            if targets.isEmpty { toast("No process selected.") }
            return
        }

        let label = describe(list)
        let risky = list.contains { $0.isSystem }

        switch action {
        case .forceQuit:
            ask(Prompt(title: "Force Quit \(label)?",
                       message: "The process is killed immediately (SIGKILL). Unsaved data in it will be lost."
                           + (risky ? "\n\nThis includes system processes. Killing them can log you out or make macOS unstable." : ""),
                       confirm: "Force Quit", destructive: true) { [weak self] in
                self?.signal(SIGKILL, list, done: "Force quit")
            })
        case .quit:
            if risky {
                ask(Prompt(title: "Quit \(label)?",
                           message: "This includes system processes. Quitting them can log you out or make macOS unstable.",
                           confirm: "Quit", destructive: true) { [weak self] in
                    self?.quit(list)
                })
            } else {
                quit(list)
            }
        case .pause:
            if risky {
                ask(Prompt(title: "Pause \(label)?",
                           message: "This includes system processes. Pausing them can freeze parts of macOS until you resume them.",
                           confirm: "Pause", destructive: true) { [weak self] in
                    self?.signal(SIGSTOP, list, done: "Paused")
                })
            } else {
                signal(SIGSTOP, list, done: "Paused")
            }
        case .resume:
            signal(SIGCONT, list, done: "Resumed")
        case .relaunch:
            relaunch(list)
        }
    }

    func setPriority(_ nice: Int32, on targets: [ProcTarget]) {
        let list = targets.filter { $0.pid > 1 && $0.pid != getpid() }
        guard !list.isEmpty else { return }
        var denied: [Int32] = []
        var failed = 0
        for t in list {
            if setpriority(PRIO_PROCESS, id_t(t.pid), nice) != 0 {
                if errno == EPERM || errno == EACCES { denied.append(t.pid) }
                else if errno != ESRCH { failed += 1 }
            }
        }
        if !denied.isEmpty {
            let pidList = denied.map(String.init).joined(separator: " ")
            askAdmin(count: denied.count,
                     what: "change the priority of",
                     command: "/usr/bin/renice -n \(nice) -p \(pidList)",
                     done: "Priority set to \(nice)")
        } else if failed > 0 {
            toast("Could not change the priority of \(failed) process(es).")
        } else {
            toast("Priority set to nice \(nice) for \(describe(list)).")
        }
    }

    func reveal(_ targets: [ProcTarget]) {
        let urls: [URL] = targets.compactMap { t in
            if let b = t.bundleURL { return b }
            return t.path.isEmpty ? nil : URL(fileURLWithPath: t.path)
        }
        guard !urls.isEmpty else { toast("No file location is known for this process."); return }
        NSWorkspace.shared.activateFileViewerSelecting(Array(Set(urls)))
    }

    func copyPIDs(_ targets: [ProcTarget]) {
        copy(targets.map { String($0.pid) }.joined(separator: ", "), what: "PID")
    }

    func copyPaths(_ targets: [ProcTarget]) {
        let paths = Array(Set(targets.map { $0.path }.filter { !$0.isEmpty })).sorted()
        guard !paths.isEmpty else { toast("No path is known for this process."); return }
        copy(paths.joined(separator: "\n"), what: "path")
    }

    // MARK: Signals

    private func signal(_ sig: Int32, _ list: [ProcTarget], done: String) {
        var denied: [ProcTarget] = []
        var failed = 0
        var ok = 0
        for t in list {
            if kill(t.pid, sig) == 0 { ok += 1; continue }
            switch errno {
            case EPERM: denied.append(t)
            case ESRCH: break                       // already gone
            default: failed += 1
            }
        }
        if !denied.isEmpty {
            let name = Self.signalName(sig)
            let pidList = denied.map { String($0.pid) }.joined(separator: " ")
            askAdmin(count: denied.count,
                     what: "send \(name) to",
                     command: "/bin/kill -\(name) \(pidList)",
                     done: done)
            if ok > 0 { toast("\(done) \(ok) process(es). \(denied.count) need administrator rights.") }
        } else if failed > 0 {
            toast("\(done) \(ok) process(es). \(failed) could not be changed.")
        } else {
            toast("\(done) \(describe(list)).")
        }
    }

    private static func signalName(_ sig: Int32) -> String {
        switch sig {
        case SIGSTOP: return "STOP"
        case SIGCONT: return "CONT"
        case SIGKILL: return "KILL"
        default: return "TERM"
        }
    }

    // MARK: Quit

    private func quit(_ list: [ProcTarget]) {
        // Registered apps are asked to quit politely. Their helper processes exit with them,
        // so they are not signalled separately (that would interfere with saving state).
        let apps = list.compactMap { t in
            NSRunningApplication(processIdentifier: t.pid).map { (t, $0) }
        }
        let bundles = apps.compactMap { $0.1.bundleURL?.path }
        let others = list.filter { t in
            !apps.contains { $0.0.pid == t.pid } &&
            !bundles.contains { !$0.isEmpty && t.path.hasPrefix($0 + "/") }
        }

        var denied: [ProcTarget] = []
        for (t, app) in apps {
            if t.paused { kill(t.pid, SIGCONT) }    // a stopped process cannot handle the quit request
            if !app.terminate() && kill(t.pid, SIGTERM) != 0 && errno == EPERM { denied.append(t) }
        }
        for t in others {
            if t.paused { kill(t.pid, SIGCONT) }
            if kill(t.pid, SIGTERM) != 0 && errno == EPERM { denied.append(t) }
        }
        if !denied.isEmpty {
            let pidList = denied.map { String($0.pid) }.joined(separator: " ")
            askAdmin(count: denied.count, what: "quit", command: "/bin/kill -TERM \(pidList)", done: "Quit")
        } else {
            toast("Quit requested for \(describe(list)). Use Force Quit if it does not close.")
        }
    }

    // MARK: Relaunch

    private func relaunch(_ list: [ProcTarget]) {
        var bundles: [URL] = []
        var seen = Set<String>()
        for t in list {
            if let url = NSRunningApplication(processIdentifier: t.pid)?.bundleURL, seen.insert(url.path).inserted {
                bundles.append(url)
            }
        }
        let bundlePaths = bundles.map { $0.path }
        // Command-line processes of the current user that are not part of an app bundle.
        let cli = list.filter { t in
            t.uid == getuid() && !t.path.isEmpty &&
            NSRunningApplication(processIdentifier: t.pid) == nil &&
            !bundlePaths.contains { t.path.hasPrefix($0 + "/") } &&
            !t.path.contains(".app/")
        }

        guard !bundles.isEmpty || !cli.isEmpty else {
            toast("Relaunch is only available for apps and for your own command-line processes.")
            return
        }

        if !cli.isEmpty && bundles.isEmpty {
            ask(Prompt(title: "Relaunch \(describe(cli))?",
                       message: "The process is stopped and started again with the same command line and working directory. Environment variables, terminal and open files are not restored.",
                       confirm: "Relaunch", destructive: true) { [weak self] in
                self?.startRelaunch(bundles: [], cli: cli)
            })
        } else {
            startRelaunch(bundles: bundles, cli: cli)
        }
    }

    private func startRelaunch(bundles: [URL], cli: [ProcTarget]) {
        let specs: [LaunchSpec] = cli.compactMap { t in
            guard let args = Self.commandLine(pid: t.pid), !args.isEmpty else { return nil }
            return LaunchSpec(executable: t.path, arguments: Array(args.dropFirst()), directory: Self.cwd(pid: t.pid))
        }
        let cliPids = cli.map { $0.pid }
        toast("Relaunching...")

        Task { @MainActor in
            var started = 0
            var problems: [String] = []

            for url in bundles {
                let running = NSWorkspace.shared.runningApplications.filter { $0.bundleURL == url }
                for app in running {
                    kill(app.processIdentifier, SIGCONT)
                    app.terminate()
                }
                var waited = 0
                while running.contains(where: { !$0.isTerminated }) && waited < 60 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 1
                }
                for app in running where !app.isTerminated { app.forceTerminate() }
                try? await Task.sleep(nanoseconds: 300_000_000)

                let config = NSWorkspace.OpenConfiguration()
                do {
                    _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
                    started += 1
                } catch {
                    problems.append("\(url.deletingPathExtension().lastPathComponent): \(error.localizedDescription)")
                }
            }

            for pid in cliPids {
                kill(pid, SIGCONT)
                kill(pid, SIGTERM)
            }
            if !cliPids.isEmpty {
                var waited = 0
                while cliPids.contains(where: { kill($0, 0) == 0 }) && waited < 40 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 1
                }
                for pid in cliPids where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            for spec in specs {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: spec.executable)
                p.arguments = spec.arguments
                if let d = spec.directory { p.currentDirectoryURL = URL(fileURLWithPath: d) }
                p.standardInput = FileHandle.nullDevice
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                do { try p.run(); started += 1 }
                catch { problems.append("\((spec.executable as NSString).lastPathComponent): \(error.localizedDescription)") }
            }

            if problems.isEmpty {
                self.toast("Relaunched \(started) item(s).")
            } else {
                self.toast("Relaunched \(started). Failed: " + problems.joined(separator: "; "))
            }
        }
    }

    /// Command line of a process (argv), read through sysctl KERN_PROCARGS2.
    private static func commandLine(pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 8 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 8 else { return nil }
        var argc: Int32 = 0
        memcpy(&argc, buf, MemoryLayout<Int32>.size)
        var i = MemoryLayout<Int32>.size
        while i < size && buf[i] != 0 { i += 1 }     // executable path
        while i < size && buf[i] == 0 { i += 1 }     // padding
        var args: [String] = []
        while args.count < Int(argc) && i < size {
            var j = i
            while j < size && buf[j] != 0 { j += 1 }
            args.append(String(decoding: buf[i..<j], as: UTF8.self))
            i = j + 1
        }
        return args
    }

    /// Current working directory of a process.
    private static func cwd(pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let sz = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, sz) == sz else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.isEmpty ? nil : path
    }

    // MARK: Administrator fallback

    private func askAdmin(count: Int, what: String, command: String, done: String) {
        let p = Prompt(title: "Administrator rights required",
                       message: "macOS needs your administrator password to \(what) \(count) process(es).",
                       confirm: "Continue") { [weak self] in
            self?.runAdmin(command, done: done)
        }
        ask(p, delayed: true)
    }

    private func runAdmin(_ command: String, done: String) {
        // `command` is built only from fixed strings and integer PIDs, so it is safe to embed.
        let script = "do shell script \"\(command)\" with administrator privileges"
        Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            let err = Pipe()
            p.standardError = err
            p.standardOutput = FileHandle.nullDevice
            var text = ""
            do {
                try p.run()
                p.waitUntilExit()
                if p.terminationStatus != 0 {
                    let data = err.fileHandleForReading.readDataToEndOfFile()
                    text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    if text.contains("-128") { text = "Cancelled." }
                }
            } catch {
                text = error.localizedDescription
            }
            let result = text
            await MainActor.run {
                self.toast(result.isEmpty ? "\(done) (administrator)." : result)
            }
        }
    }

    // MARK: Helpers

    private func ask(_ p: Prompt, delayed: Bool = false) {
        if delayed {
            // Wait for the previous alert to finish dismissing before showing the next one.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.prompt = p }
        } else {
            prompt = p
        }
    }

    private func copy(_ s: String, what: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        toast("Copied \(what) to the clipboard.")
    }

    private func describe(_ list: [ProcTarget]) -> String {
        if list.count == 1, let t = list.first { return "\(t.name) (PID \(t.pid))" }
        let names = Set(list.map { $0.name })
        if names.count == 1, let n = names.first { return "\(n) (\(list.count) processes)" }
        return "\(list.count) processes"
    }

    func toast(_ text: String) {
        message = text
        messageToken += 1
        let token = messageToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.messageToken == token else { return }
            self.message = nil
        }
    }
}

// MARK: - Context menu

/// The right-click menu used by every process list in the app.
struct ProcessMenuItems: View {
    let targets: [ProcTarget]
    let controller: ProcessController

    private var suffix: String { targets.count > 1 ? " (\(targets.count) processes)" : "" }

    var body: some View {
        if targets.isEmpty {
            EmptyView()
        } else {
            let anyPaused = targets.contains { $0.paused }
            let anyRunning = targets.contains { !$0.paused }

            Button("Pause" + suffix) { controller.perform(.pause, on: targets) }
                .disabled(!anyRunning)
            Button("Resume" + suffix) { controller.perform(.resume, on: targets) }
                .disabled(!anyPaused)
            Divider()
            Button("Quit" + suffix) { controller.perform(.quit, on: targets) }
            Button("Force Quit" + suffix) { controller.perform(.forceQuit, on: targets) }
            Button("Relaunch" + suffix) { controller.perform(.relaunch, on: targets) }
            Divider()
            Menu("Priority") {
                Button("Lower (nice 10)") { controller.setPriority(10, on: targets) }
                Button("Normal (nice 0)") { controller.setPriority(0, on: targets) }
                Button("Higher (nice -5, needs admin)") { controller.setPriority(-5, on: targets) }
            }
            Divider()
            Button("Reveal in Finder") { controller.reveal(targets) }
            Button("Copy PID") { controller.copyPIDs(targets) }
            Button("Copy Path") { controller.copyPaths(targets) }
        }
    }
}

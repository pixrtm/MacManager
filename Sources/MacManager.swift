import SwiftUI
import AppKit
import Darwin
import Combine

// MARK: - Models

struct ProcAgg: Identifiable {
    var id: String { name }
    let name: String
    let count: Int
    let cpu: Double      // % of total machine capacity (0-100)
    let mem: UInt64      // bytes (memory footprint)
}

enum Thermal: String {
    case nominal = "NOMINAL"
    case fair = "FAIR"
    case serious = "SERIOUS"
    case critical = "CRITICAL"
    case unknown = "UNKNOWN"
}

// MARK: - Metrics

final class MetricsStore: ObservableObject {
    static let interval: TimeInterval = 2.0
    private let alpha = 0.35   // exponential smoothing: keeps values from jumping around

    @Published var cpu: Double = 0
    @Published var cores: [Double] = []
    @Published var cpuHistory: [Double] = []
    @Published var thermal: Thermal = .unknown
    @Published var load1: Double = 0

    @Published var ramTotal: UInt64 = 0
    @Published var ramUsed: UInt64 = 0
    @Published var ramApp: UInt64 = 0
    @Published var ramWired: UInt64 = 0
    @Published var ramCompressed: UInt64 = 0
    @Published var pressure: Double = 0      // 0-100 (100 = saturated)
    @Published var swapUsed: UInt64 = 0
    @Published var swapTotal: UInt64 = 0

    @Published var topCPU: [ProcAgg] = []
    @Published var topMem: [ProcAgg] = []
    @Published var uptime: TimeInterval = 0

    @Published var log: [String] = []
    @Published var boot: [String] = []
    private var tickCount = 0

    func runBoot() {
        guard boot.isEmpty else { return }
        let steps = ["> init mach host ............ ok",
                     "> attach cpu load sampler ... ok",
                     "> attach vm statistics ...... ok",
                     "> attach process table ...... ok",
                     "> stream started (\(Int(MetricsStore.interval)) s)"]
        for (i, s) in steps.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15 * Double(i)) { [weak self] in
                self?.boot.append(s)
            }
        }
    }

    private var timer: AnyCancellable?
    private var prevCores: [host_cpu_load_info] = []
    private var prevProcTime: [Int32: Double] = [:]
    private var smoothProc: [String: Double] = [:]
    private var nameCache: [Int32: String] = [:]
    private var lastSample = Date()
    private var toSeconds: Double = 1e-9

    func start() {
        guard timer == nil else { return }
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        if tb.denom != 0 { toSeconds = Double(tb.numer) / Double(tb.denom) / 1e9 }
        ramTotal = ProcessInfo.processInfo.physicalMemory
        lastSample = Date()
        refresh()
        timer = Timer.publish(every: Self.interval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.refresh() }
    }

    func stop() { timer?.cancel(); timer = nil }

    private func refresh() {
        updateCPU()
        updateMemory()
        updateThermal()
        updateProcesses()
        uptime = ProcessInfo.processInfo.systemUptime
        var l = [Double](repeating: 0, count: 3)
        getloadavg(&l, 3)
        load1 = l[0]
        appendLog()
    }

    // CPU
    private func updateCPU() {
        var n: natural_t = 0
        var info: processor_info_array_t?
        var cnt: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &n, &info, &cnt) == KERN_SUCCESS,
              let info else { return }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(cnt) * vm_size_t(MemoryLayout<integer_t>.size))
        }
        let count = Int(n)
        let p = UnsafeRawPointer(info).bindMemory(to: host_cpu_load_info.self, capacity: count)
        var now: [host_cpu_load_info] = []
        for i in 0..<count { now.append(p[i]) }

        if prevCores.count == count {
            var per: [Double] = []
            var busySum = 0.0, allSum = 0.0
            for i in 0..<count {
                let a = now[i].cpu_ticks, b = prevCores[i].cpu_ticks
                let busy = Double(a.0 &- b.0) + Double(a.1 &- b.1) + Double(a.3 &- b.3)
                let idle = Double(a.2 &- b.2)
                let all = busy + idle
                let pct = all > 0 ? busy / all * 100 : 0
                let old = i < cores.count ? cores[i] : pct
                per.append(old + alpha * (pct - old))
                busySum += busy; allSum += all
            }
            let total = allSum > 0 ? busySum / allSum * 100 : 0
            cpu = cpu + alpha * (total - cpu)
            cores = per
            cpuHistory.append(cpu)
            if cpuHistory.count > 90 { cpuHistory.removeFirst(cpuHistory.count - 90) }
        } else {
            cores = Array(repeating: 0, count: count)
        }
        prevCores = now
    }

    // Memory / swap
    private func updateMemory() {
        var s = vm_statistics64()
        var c = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &s) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(c)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &c)
            }
        }
        guard kr == KERN_SUCCESS else { return }
        let page = UInt64(vm_kernel_page_size)
        let internalPages = UInt64(s.internal_page_count)
        let purgeable = UInt64(s.purgeable_count)
        let app = (internalPages > purgeable ? internalPages - purgeable : 0) * page
        let wired = UInt64(s.wire_count) * page
        let comp = UInt64(s.compressor_page_count) * page
        ramApp = app
        ramWired = wired
        ramCompressed = comp
        // Same definition as "Memory Used" in Activity Monitor
        ramUsed = min(ramTotal, app + wired + comp)

        var level: Int32 = 100
        var lsz = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_level", &level, &lsz, nil, 0) == 0 {
            pressure = Double(100 - level)
        }

        var u = xsw_usage()
        var sz = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &u, &sz, nil, 0) == 0 {
            swapUsed = u.xsu_used
            swapTotal = u.xsu_total
        }
    }

    private func updateThermal() {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = .nominal
        case .fair: thermal = .fair
        case .serious: thermal = .serious
        case .critical: thermal = .critical
        @unknown default: thermal = .unknown
        }
    }

    // Processes (grouped by name: "Cursor x 21")
    private func procName(_ pid: pid_t) -> String {
        if let n = nameCache[pid] { return n }
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        var name = ""
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
            name = (String(cString: buf) as NSString).lastPathComponent
        }
        if name.isEmpty {
            var b2 = [CChar](repeating: 0, count: 64)
            if proc_name(pid, &b2, UInt32(b2.count)) > 0 { name = String(cString: b2) }
        }
        if name.isEmpty { name = "pid \(pid)" }
        nameCache[pid] = name
        return name
    }

    private func updateProcesses() {
        let now = Date()
        let dt = max(0.5, now.timeIntervalSince(lastSample))
        lastSample = now
        let cores = Double(max(1, ProcessInfo.processInfo.processorCount))

        let need = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard need > 0 else { return }
        var pids = [pid_t](repeating: 0, count: Int(need) / MemoryLayout<pid_t>.stride + 32)
        let got = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard got > 0 else { return }
        let n = Int(got) / MemoryLayout<pid_t>.stride

        var cpuBy: [String: Double] = [:]
        var memBy: [String: UInt64] = [:]
        var cntBy: [String: Int] = [:]
        var nextTime: [Int32: Double] = [:]
        var alive = Set<Int32>()

        for i in 0..<n {
            let pid = pids[i]
            if pid <= 0 { continue }
            var ru = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &ru) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            guard ok == 0 else { continue }
            alive.insert(pid)
            let t = Double(ru.ri_user_time &+ ru.ri_system_time) * toSeconds
            nextTime[pid] = t
            let name = procName(pid)
            var pct = 0.0
            if let prev = prevProcTime[pid] { pct = max(0, (t - prev) / dt) * 100 / cores }
            cpuBy[name, default: 0] += pct
            memBy[name, default: 0] += ru.ri_phys_footprint
            cntBy[name, default: 0] += 1
        }
        prevProcTime = nextTime
        nameCache = nameCache.filter { alive.contains($0.key) }

        var rows: [ProcAgg] = []
        for (name, mem) in memBy {
            let raw = cpuBy[name] ?? 0
            let old = smoothProc[name] ?? raw
            let sm = old + alpha * (raw - old)
            smoothProc[name] = sm
            rows.append(ProcAgg(name: name, count: cntBy[name] ?? 1, cpu: min(100, sm), mem: mem))
        }
        smoothProc = smoothProc.filter { memBy[$0.key] != nil }
        // Processes owned by root or other users cannot be read without admin rights,
        // but they are part of the App total. Show the difference so the list adds up.
        let readable = memBy.values.reduce(0, +)
        if ramApp > readable {
            rows.append(ProcAgg(name: "System and other users (unreadable)", count: 1, cpu: 0, mem: ramApp - readable))
        }
        topCPU = Array(rows.sorted { $0.cpu > $1.cpu }.prefix(12))
        // Memory: show the 11 largest groups, then one row with everything else,
        // so the list adds up to the memory actually in use.
        let byMem = rows.sorted { $0.mem > $1.mem }
        var memRows = Array(byMem.prefix(11))
        let rest = byMem.dropFirst(11)
        if !rest.isEmpty {
            let restMem = rest.reduce(UInt64(0)) { $0 + $1.mem }
            memRows.append(ProcAgg(name: "Other processes (\(rest.count))", count: 1, cpu: 0, mem: restMem))
        }
        topMem = memRows.sorted { $0.mem > $1.mem }
    }

    // Terminal mode log
    private func appendLog() {
        tickCount += 1
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        let t = f.string(from: Date())
        let c = topCPU.first.map { "\($0.name) \(Fmt.p1($0.cpu))" } ?? "-"
        let m = topMem.first.map { "\($0.name) \(Fmt.gb($0.mem))" } ?? "-"
        var lines = ["[\(t)] cpu=\(Fmt.p1(cpu)) mem=\(Fmt.gb(ramUsed))/\(Fmt.gb(ramTotal)) swap=\(Fmt.gb(swapUsed)) press=\(Int(pressure))% load=\(String(format: "%.2f", load1))",
                     "[\(t)]   top.cpu> \(c)",
                     "[\(t)]   top.mem> \(m)"]
        if swapUsed > 1_073_741_824 { lines.append("[\(t)] WARN swap > 1 GB: system is swapping, close heavy apps") }
        if cpu > 85 { lines.append("[\(t)] WARN cpu > 85%") }
        log.append(contentsOf: lines)
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }
}

// MARK: - Formatting

enum Fmt {
    static func gb(_ b: UInt64) -> String { String(format: "%.1f GB", Double(b) / 1_073_741_824) }
    static func p0(_ v: Double) -> String { String(format: "%.0f %%", v) }
    static func p1(_ v: Double) -> String { String(format: "%.1f%%", v) }
    static func clock(_ s: TimeInterval) -> String {
        let t = Int(s); return String(format: "%02d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
    }
    static func pad(_ s: String, _ n: Int) -> String {
        s.count >= n ? String(s.prefix(n)) : s + String(repeating: " ", count: n - s.count)
    }
    static func ascii(_ f: Double, _ w: Int = 24) -> String {
        let k = max(0, min(w, Int((max(0, min(1, f)) * Double(w)).rounded())))
        return "[" + String(repeating: "█", count: k) + String(repeating: "░", count: w - k) + "]"
    }
}

// MARK: - Dashboard (flat, plain)

private func level(_ f: Double) -> Color {
    if f >= 0.9 { return Color(red: 0.78, green: 0.16, blue: 0.16) }
    if f >= 0.7 { return Color(red: 0.85, green: 0.52, blue: 0.10) }
    return Color(red: 0.16, green: 0.38, blue: 0.64)
}

struct FlatBar: View {
    var value: Double          // 0…1
    var color: Color? = nil
    var height: CGFloat = 14
    var body: some View {
        GeometryReader { g in
            let v = max(0, min(1, value))
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.primary.opacity(0.08))
                Rectangle().fill(color ?? level(v)).frame(width: g.size.width * v)
                Rectangle().stroke(Color.primary.opacity(0.28), lineWidth: 1)
            }
        }
        .frame(height: height)
    }
}

struct SectionHeader: View {
    let title: String
    var right: String = ""
    var body: some View {
        HStack {
            Text(title).font(.system(size: 11, weight: .bold)).tracking(0.8)
            Spacer()
            Text(right).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.bottom, 2)
    }
}

struct Graph: View {
    let values: [Double]
    var body: some View {
        Canvas { ctx, size in
            var grid = Path()
            for i in 1..<4 {
                let y = size.height * CGFloat(i) / 4
                grid.move(to: CGPoint(x: 0, y: y)); grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            ctx.stroke(grid, with: .color(.primary.opacity(0.10)), lineWidth: 1)
            guard values.count > 1 else { return }
            var line = Path()
            let step = size.width / CGFloat(max(values.count - 1, 1))
            for (i, v) in values.enumerated() {
                let pt = CGPoint(x: CGFloat(i) * step, y: size.height * (1 - CGFloat(max(0, min(100, v)) / 100)))
                if i == 0 { line.move(to: pt) } else { line.addLine(to: pt) }
            }
            ctx.stroke(line, with: .color(level(values.last! / 100)), lineWidth: 1.5)
        }
        .frame(height: 56)
        .overlay(Rectangle().stroke(Color.primary.opacity(0.28), lineWidth: 1))
    }
}

struct ProcTable: View {
    let rows: [ProcAgg]
    let showCPU: Bool
    let total: Double
    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { i, r in
                HStack(spacing: 8) {
                    Text(r.count > 1 ? "\(r.name) × \(r.count)" : r.name)
                        .font(.system(size: 12)).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    FlatBar(value: showCPU ? r.cpu / 100 : Double(r.mem) / max(1, total), height: 8)
                        .frame(width: 110)
                    Text(showCPU ? Fmt.p1(r.cpu) : Fmt.gb(r.mem))
                        .font(.system(size: 12).monospacedDigit())
                        .frame(width: 70, alignment: .trailing)
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .background(i % 2 == 0 ? Color.primary.opacity(0.04) : Color.clear)
            }
        }
        .overlay(Rectangle().stroke(Color.primary.opacity(0.20), lineWidth: 1))
    }
}

struct ClassicView: View {
    @ObservedObject var m: MetricsStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // CPU
                VStack(alignment: .leading, spacing: 6) {
                    SectionHeader(title: "CPU", right: "Thermal: \(m.thermal.rawValue)   Load: \(String(format: "%.2f", m.load1))")
                    HStack(alignment: .firstTextBaseline) {
                        Text(String(format: "%.1f %%", m.cpu))
                            .font(.system(size: 28, weight: .semibold).monospacedDigit())
                    }
                    FlatBar(value: m.cpu / 100)
                    Graph(values: m.cpuHistory)
                    let cols = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
                    LazyVGrid(columns: cols, spacing: 4) {
                        ForEach(Array(m.cores.enumerated()), id: \.offset) { i, v in
                            HStack(spacing: 6) {
                                Text("C\(i)").font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary).frame(width: 22, alignment: .leading)
                                FlatBar(value: v / 100, height: 8)
                                Text(String(format: "%.0f", v)).font(.system(size: 10).monospacedDigit()).frame(width: 24, alignment: .trailing)
                            }
                        }
                    }
                    Text("CPU usage").font(.system(size: 11, weight: .semibold)).padding(.top, 6)
                    ProcTable(rows: m.topCPU, showCPU: true, total: 1)
                }
                Divider()
                // RAM
                VStack(alignment: .leading, spacing: 6) {
                    SectionHeader(title: "MEMORY", right: "Pressure: \(Int(m.pressure))%")
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(Fmt.gb(m.ramUsed))")
                            .font(.system(size: 28, weight: .semibold).monospacedDigit())
                        Text("of \(Fmt.gb(m.ramTotal))").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    FlatBar(value: m.ramTotal == 0 ? 0 : Double(m.ramUsed) / Double(m.ramTotal))
                    HStack {
                        stat("App", Fmt.gb(m.ramApp))
                        stat("Wired", Fmt.gb(m.ramWired))
                        stat("Compressed", Fmt.gb(m.ramCompressed))
                    }
                    Text("Memory usage").font(.system(size: 11, weight: .semibold)).padding(.top, 6)
                    ProcTable(rows: m.topMem, showCPU: false, total: Double(max(1, m.topMem.first?.mem ?? 1)))
                    Text("Bars are relative to the largest app. Shared memory is counted in every process that uses it, so the list can add up to more than the App total.")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Divider()
                // Swap
                VStack(alignment: .leading, spacing: 6) {
                    SectionHeader(title: "SWAP", right: m.swapTotal == 0 ? "no swap file allocated" : "\(Fmt.gb(m.swapUsed)) / \(Fmt.gb(m.swapTotal))")
                    HStack(alignment: .firstTextBaseline) {
                        Text(Fmt.gb(m.swapUsed)).font(.system(size: 28, weight: .semibold).monospacedDigit())
                        Text(m.swapTotal == 0 ? "used (macOS creates swap on demand)" : "used of \(Fmt.gb(m.swapTotal))")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    FlatBar(value: m.swapTotal == 0 ? 0 : Double(m.swapUsed) / Double(m.swapTotal))
                }
            }
            .padding(20)
        }
    }

    private func stat(_ t: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(t.uppercased()).font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
            Text(v).font(.system(size: 12).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Terminal mode

struct TerminalView: View {
    @ObservedObject var m: MetricsStore
    private let green = Color(red: 0.20, green: 1.0, blue: 0.40)
    private let dim = Color(red: 0.10, green: 0.55, blue: 0.22)
    private let font = Font.custom("Menlo", size: 12)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            dashboard
                .padding(.horizontal, 14).padding(.top, 12)
            Text(String(repeating: "─", count: 90)).font(font).foregroundColor(dim).lineLimit(1)
                .padding(.horizontal, 14)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(m.boot.enumerated()), id: \.offset) { _, l in
                            Text(l).font(font).foregroundColor(green)
                        }
                        ForEach(Array(m.log.enumerated()), id: \.offset) { i, l in
                            Text(l).font(font)
                                .foregroundColor(l.contains("WARN") ? Color(red: 1, green: 0.8, blue: 0.2) : (l.contains("top.") ? dim : green))
                                .id(i)
                        }
                        TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
                            let on = Int(ctx.date.timeIntervalSince1970 * 2) % 2 == 0
                            Text("root@mac:~# " + (on ? "█" : " ")).font(font).foregroundColor(green)
                        }
                        .id("end")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                }
                .onChange(of: m.log.count) { _ in proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        .background(Color.black)
        .shadow(color: green.opacity(0.0), radius: 0)
        .onAppear { m.runBoot() }
    }

    private var dashboard: some View {
        let ramF = m.ramTotal == 0 ? 0 : Double(m.ramUsed) / Double(m.ramTotal)
        let swpF = m.swapTotal == 0 ? 0 : Double(m.swapUsed) / Double(m.swapTotal)
        var out: [String] = []
        out.append("MACMANAGER :: SYSTEM MONITOR    uptime \(Fmt.clock(m.uptime))    thermal \(m.thermal.rawValue)")
        out.append("")
        out.append("CPU  \(Fmt.ascii(m.cpu / 100)) \(Fmt.pad(Fmt.p1(m.cpu), 7))  load \(String(format: "%.2f", m.load1))")
        out.append("MEM  \(Fmt.ascii(ramF)) \(Fmt.pad(Fmt.p1(ramF * 100), 7))  \(Fmt.gb(m.ramUsed)) / \(Fmt.gb(m.ramTotal))")
        out.append("SWP  \(Fmt.ascii(swpF)) \(Fmt.pad(Fmt.p1(swpF * 100), 7))  \(Fmt.gb(m.swapUsed)) / \(Fmt.gb(m.swapTotal))")
        out.append("PRS  \(Fmt.ascii(m.pressure / 100)) \(Fmt.pad(Fmt.p0(m.pressure), 7))  memory pressure")
        out.append("")
        let cpuCols = m.cores.enumerated().map { "c\($0.offset)\(Fmt.ascii($0.element / 100, 8))" }
        out.append(cpuCols.joined(separator: " "))
        out.append("")
        out.append(Fmt.pad("TOP CPU", 36) + "TOP MEM")
        for i in 0..<6 {
            let a = i < m.topCPU.count ? m.topCPU[i] : nil
            let b = i < m.topMem.count ? m.topMem[i] : nil
            let l = a.map { Fmt.pad($0.name, 24) + Fmt.pad(Fmt.p1($0.cpu), 8) } ?? ""
            let r = b.map { Fmt.pad($0.name, 24) + Fmt.gb($0.mem) } ?? ""
            out.append(Fmt.pad(l, 36) + r)
        }
        return Text(out.joined(separator: "\n"))
            .font(font).foregroundColor(green)
            .shadow(color: green.opacity(0.45), radius: 3)
            .lineSpacing(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 6)
    }
}

// MARK: - Window

enum Mode: String { case classic, terminal }

struct ContentView: View {
    @StateObject private var m = MetricsStore()
    @AppStorage("mm.mode") private var mode: String = Mode.classic.rawValue

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("MacManager").font(.system(size: 13, weight: .semibold))
                Spacer()
                Picker("", selection: $mode) {
                    Text("Dashboard").tag(Mode.classic.rawValue)
                    Text("Terminal").tag(Mode.terminal.rawValue)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 190)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Color(nsColor: .windowBackgroundColor))
            Divider()
            if mode == Mode.terminal.rawValue {
                TerminalView(m: m)
            } else {
                ClassicView(m: m)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .frame(minWidth: 620, minHeight: 640)
        .onAppear { m.start() }
        .onDisappear { m.stop() }
    }
}

@main
struct MacManagerApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
            .defaultSize(width: 680, height: 780)
            .commands { CommandGroup(replacing: .newItem) { } }
    }
}

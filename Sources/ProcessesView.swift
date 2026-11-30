import SwiftUI
import AppKit

enum ProcScope: String, CaseIterable, Identifiable {
    case all = "All"
    case apps = "Apps"
    case mine = "My processes"
    case paused = "Paused"
    var id: String { rawValue }
}

/// View state lives in an object instead of @State, so the project builds with only the
/// Command Line Tools (the @State macro plugin ships with full Xcode).
final class ProcessesViewState: ObservableObject {
    @Published var selection = Set<Int32>()
    @Published var search = ""
    @Published var scope: ProcScope = .all
    @Published var sortOrder = [KeyPathComparator(\ProcRow.cpu, order: .reverse)]
}

struct ProcessesView: View {
    @ObservedObject var m: MetricsStore
    let controller: ProcessController
    @StateObject private var state = ProcessesViewState()

    private var selection: Set<Int32> { state.selection }
    private var search: String { state.search }
    private var scope: ProcScope { state.scope }
    private var sortOrder: [KeyPathComparator<ProcRow>] { state.sortOrder }

    private var rows: [ProcRow] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        let me = getuid()
        return m.processes
            .filter { r in
                switch scope {
                case .all: return true
                case .apps: return r.isApp
                case .mine: return r.uid == me
                case .paused: return r.paused
                }
            }
            .filter { r in
                q.isEmpty || r.name.lowercased().contains(q) || String(r.pid) == q || r.user.lowercased().contains(q)
            }
            .sorted(using: sortOrder)
    }

    private func targets(for ids: Set<Int32>) -> [ProcTarget] {
        ids.compactMap { m.processIndex[$0]?.target }.sorted { $0.pid < $1.pid }
    }

    var body: some View {
        let shown = rows
        VStack(spacing: 0) {
            toolbar
            Divider()
            Table(shown, selection: $state.selection, sortOrder: $state.sortOrder) {
                TableColumn("Name", value: \.name) { r in
                    HStack(spacing: 6) {
                        ProcIcon(pid: r.pid, isApp: r.bundleURL != nil)
                        Text(r.name).lineLimit(1)
                    }
                    .foregroundColor(r.paused ? .orange : .primary)
                }
                .width(min: 140, ideal: 220)
                TableColumn("PID", value: \.pid) { r in
                    Text(String(r.pid)).monospacedDigit()
                }
                .width(min: 50, ideal: 60, max: 80)
                TableColumn("CPU", value: \.cpu) { r in
                    Text(r.readable ? Fmt.p1(r.cpu) : "-").monospacedDigit()
                }
                .width(min: 55, ideal: 65, max: 90)
                TableColumn("Memory", value: \.mem) { r in
                    Text(r.readable ? Fmt.size(r.mem) : "-").monospacedDigit()
                }
                .width(min: 70, ideal: 80, max: 110)
                TableColumn("Threads", value: \.threads) { r in
                    Text(r.threads > 0 ? String(r.threads) : "-").monospacedDigit()
                }
                .width(min: 50, ideal: 60, max: 80)
                TableColumn("User", value: \.user) { r in
                    Text(r.user).lineLimit(1)
                }
                .width(min: 60, ideal: 90)
                TableColumn("Status", value: \.statusLabel) { r in
                    Text(r.statusLabel)
                        .foregroundColor(r.paused ? .orange : .secondary)
                }
                .width(min: 60, ideal: 70, max: 90)
            }
            .contextMenu(forSelectionType: Int32.self) { ids in
                ProcessMenuItems(targets: targets(for: ids), controller: controller)
            }
            Divider()
            footer(shown.count)
        }
    }

    private var selected: [ProcTarget] { targets(for: selection) }

    private var toolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search name, PID or user", text: $state.search)
                    .textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { state.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.07)))
            .frame(maxWidth: 260)

            Picker("", selection: $state.scope) {
                ForEach(ProcScope.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .frame(width: 130)

            Spacer()

            let sel = selected
            Button { controller.perform(.pause, on: sel) } label: { Label("Pause", systemImage: "pause.fill") }
                .disabled(sel.isEmpty || sel.allSatisfy { $0.paused })
            Button { controller.perform(.resume, on: sel) } label: { Label("Resume", systemImage: "play.fill") }
                .disabled(sel.isEmpty || !sel.contains { $0.paused })
            Button { controller.perform(.quit, on: sel) } label: { Label("Quit", systemImage: "xmark") }
                .disabled(sel.isEmpty)
            Button { controller.perform(.forceQuit, on: sel) } label: { Label("Force Quit", systemImage: "bolt.slash.fill") }
                .disabled(sel.isEmpty)
            Button { controller.perform(.relaunch, on: sel) } label: { Label("Relaunch", systemImage: "arrow.clockwise") }
                .disabled(sel.isEmpty)
        }
        .labelStyle(.iconOnly)
        .help("Select processes, then use these buttons or right-click for more actions")
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func footer(_ shown: Int) -> some View {
        HStack(spacing: 14) {
            Text("\(shown) of \(m.processes.count) processes")
            Text("\(m.threadTotal) threads")
            if m.processes.contains(where: { $0.paused }) {
                Text("\(m.processes.filter { $0.paused }.count) paused").foregroundColor(.orange)
            }
            Spacer()
            if !selection.isEmpty { Text("\(selection.count) selected") }
            Text("CPU is the share of the whole machine").foregroundStyle(.secondary)
        }
        .font(.system(size: 11).monospacedDigit())
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// Small app icon for registered apps, a generic symbol for everything else.
struct ProcIcon: View {
    let pid: Int32
    let isApp: Bool

    var body: some View {
        if isApp, let icon = NSRunningApplication(processIdentifier: pid)?.icon {
            Image(nsImage: icon).resizable().frame(width: 16, height: 16)
        } else {
            Image(systemName: "terminal")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
        }
    }
}

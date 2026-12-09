// UsageMeter — a small windowed meter for Claude plan usage plus this Mac's
// CPU / memory / disk / network.
import SwiftUI
import AppKit
import Darwin
import Security

// MARK: - Sampling (this Mac)

@MainActor
final class Sampler: ObservableObject {
    @Published var cpu: Double = 0              // 0...1
    @Published var cpuHistory: [Double] = Array(repeating: 0, count: 60)
    @Published var memUsed: UInt64 = 0
    @Published var memTotal: UInt64 = ProcessInfo.processInfo.physicalMemory
    @Published var diskUsed: UInt64 = 0
    @Published var diskTotal: UInt64 = 0
    @Published var netIn: Double = 0            // bytes/s
    @Published var netOut: Double = 0

    private var lastTicks: (busy: UInt64, total: UInt64)?
    private var lastNet: (rx: UInt64, tx: UInt64, t: Date)?
    private var timer: Timer?

    init() {
        sample()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample() }
        }
    }

    func sample() {
        sampleCPU(); sampleMemory(); sampleDisk(); sampleNetwork()
    }

    private func sampleCPU() {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard r == KERN_SUCCESS else { return }
        let t = info.cpu_ticks // user, system, idle, nice
        let busy = UInt64(t.0) + UInt64(t.1) + UInt64(t.3)
        let total = busy + UInt64(t.2)
        if let last = lastTicks, total > last.total {
            cpu = Double(busy &- last.busy) / Double(total - last.total)
            cpuHistory.removeFirst()
            cpuHistory.append(cpu)
        }
        lastTicks = (busy, total)
    }

    private func sampleMemory() {
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let r = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard r == KERN_SUCCESS else { return }
        let page = UInt64(vm_kernel_page_size)
        // Same definition as Activity Monitor's "Memory Used": app + wired + compressed.
        let app = UInt64(vm.internal_page_count) &- UInt64(vm.purgeable_count)
        memUsed = (app + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)) * page
    }

    private func sampleDisk() {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        guard let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys),
              let total = v.volumeTotalCapacity,
              let free = v.volumeAvailableCapacityForImportantUsage else { return }
        diskTotal = UInt64(total)
        diskUsed = UInt64(total) &- UInt64(free)
    }

    private func sampleNetwork() {
        var rx: UInt64 = 0, tx: UInt64 = 0
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return }
        defer { freeifaddrs(head) }
        var p = head
        while let a = p {
            defer { p = a.pointee.ifa_next }
            guard let addr = a.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
                  let data = a.pointee.ifa_data else { continue }
            let name = String(cString: a.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue } // physical Ethernet / Wi-Fi only
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            rx += UInt64(d.ifi_ibytes); tx += UInt64(d.ifi_obytes)
        }
        let now = Date()
        if let last = lastNet {
            let dt = now.timeIntervalSince(last.t)
            if dt > 0 {
                // Counters are 32-bit and can wrap; treat a backwards jump as zero.
                netIn = rx >= last.rx ? Double(rx - last.rx) / dt : 0
                netOut = tx >= last.tx ? Double(tx - last.tx) / dt : 0
            }
        }
        lastNet = (rx, tx, now)
    }
}

// MARK: - Claude plan usage

struct LimitBar: Identifiable {
    let id: String
    let label: String
    let pct: Double        // 0...100
    let resets: Date?
}

/// Reads Claude plan limits the same way Claude Code's /usage does: it borrows
/// Claude Code's own sign-in from the Keychain (read-only) and asks Anthropic for
/// the current utilization. It never refreshes or rewrites the sign-in, so it
/// can't interfere with Claude Code; if the token has expired, using Claude Code
/// once renews it.
@MainActor
final class ClaudeUsage: ObservableObject {
    @Published var bars: [LimitBar] = []
    @Published var status: String? = "Loading…"
    @Published var loading = false

    private var token: String?
    private var timer: Timer?

    private static let windows: [(key: String, label: String)] = [
        ("five_hour", "Session"),
        ("seven_day", "Week"),
        ("seven_day_opus", "Week · Opus"),
        ("seven_day_sonnet", "Week · Sonnet"),
    ]

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        guard !loading else { return }
        loading = true
        Task { await load(retry: true); loading = false }
    }

    /// Reads the sign-in through /usr/bin/security, the same tool Claude Code uses to
    /// store it. The Keychain item already trusts that tool, so this doesn't prompt
    /// for a password after Claude Code renews its token or after a rebuild (a direct
    /// SecItemCopyMatching read did, because its permission was tied to one build).
    nonisolated private static func readToken() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let t = oauth["accessToken"] as? String else { return nil }
        return t
    }

    private func load(retry: Bool) async {
        if token == nil { token = await Task.detached { Self.readToken() }.value }
        guard let t = token else { status = "Sign in to Claude Code"; return }
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.timeoutInterval = 15
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 || code == 403 {
                token = nil // Claude Code may have renewed it; re-read once.
                if retry { await load(retry: false) } else { status = "Sign-in expired — open Claude Code" }
                return
            }
            guard code == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                status = "Usage unavailable (\(code))"; return
            }
            var out: [LimitBar] = []
            for w in Self.windows {
                guard let d = json[w.key] as? [String: Any],
                      let u = (d["utilization"] as? NSNumber)?.doubleValue else { continue }
                out.append(LimitBar(id: w.key, label: w.label, pct: u,
                                    resets: (d["resets_at"] as? String).flatMap(parseDate)))
            }
            bars = out
            status = out.isEmpty ? "No limits reported" : nil
        } catch {
            status = bars.isEmpty ? "Offline" : nil
        }
    }

    private func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

// MARK: - Formatting

func gb(_ b: UInt64) -> String {
    let v = Double(b) / 1_073_741_824
    return v >= 100 ? String(format: "%.0f", v) : String(format: "%.1f", v)
}
func rate(_ b: Double) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .decimal) + "/s"
}
func resetText(_ d: Date?) -> String? {
    guard let d else { return nil }
    let f = DateFormatter()
    f.dateFormat = Calendar.current.isDateInToday(d) ? "h:mm a" : "EEE h a"
    return "resets " + f.string(from: d)
}

// MARK: - Theme

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

enum Theme {
    static let bg     = Color(hex: 0x0E0B10)
    static let panel  = Color(hex: 0x1A1520)
    static let track  = Color(hex: 0x2A2230)
    static let text   = Color(hex: 0xF2E9F0)
    static let dim    = Color(hex: 0x8C7F8A)
    static let pink   = Color(hex: 0xFF4FA3)
    static let rose   = Color(hex: 0xFF8AC5)
    static let green  = Color(hex: 0x3DFFA0)
    static let mint   = Color(hex: 0x1FC97A)
    static let red    = Color(hex: 0xFF3B4E)
    static let ember  = Color(hex: 0xC4162A)
}

let labelFont = Font.system(size: 8.5, weight: .bold, design: .rounded)
let valueFont = Font.system(size: 10.5, weight: .medium, design: .rounded).monospacedDigit()
let noteFont  = Font.system(size: 9, weight: .regular, design: .rounded).monospacedDigit()

// MARK: - Views

struct Card<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 9) { content }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.panel))
    }
}

struct MeterRow: View {
    let label: String
    let fraction: Double
    let detail: String
    var note: String? = nil
    let colors: [Color]
    var body: some View {
        let f = max(0, min(1, fraction))
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(label.uppercased()).font(labelFont).tracking(1.1).foregroundStyle(Theme.dim)
                Spacer(minLength: 4)
                Text(detail).font(valueFont).foregroundStyle(Theme.text)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.track)
                    Capsule()
                        .fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(3, f * g.size.width))
                        .shadow(color: colors.last!.opacity(0.6), radius: 3)
                        .animation(.easeOut(duration: 0.5), value: f)
                }
            }
            .frame(height: 4)
            if let note {
                Text(note).font(noteFont).foregroundStyle(Theme.dim)
            }
        }
    }
}

struct Sparkline: View {
    let values: [Double]
    var body: some View {
        GeometryReader { g in
            let step = g.size.width / CGFloat(max(values.count - 1, 1))
            let pts = values.enumerated().map { i, v in
                CGPoint(x: CGFloat(i) * step,
                        y: 2 + (g.size.height - 4) * (1 - CGFloat(min(max(v, 0), 1))))
            }
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 0, y: g.size.height))
                    pts.forEach { p.addLine(to: $0) }
                    p.addLine(to: CGPoint(x: g.size.width, y: g.size.height))
                    p.closeSubpath()
                }
                .fill(LinearGradient(colors: [Theme.pink.opacity(0.35), Theme.pink.opacity(0)],
                                     startPoint: .top, endPoint: .bottom))
                Path { p in p.addLines(pts) }
                    .stroke(LinearGradient(colors: [Theme.rose, Theme.pink],
                                           startPoint: .leading, endPoint: .trailing),
                            style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                    .shadow(color: Theme.pink.opacity(0.7), radius: 3)
            }
        }
        .frame(height: 26)
    }
}

struct ContentView: View {
    var inMenu = false
    @EnvironmentObject private var s: Sampler
    @EnvironmentObject private var claude: ClaudeUsage
    @Environment(\.openWindow) private var openWindow
    @AppStorage("pinned") private var pinned = false
    @AppStorage("macCollapsed") private var macCollapsed = false

    private func claudeColors(_ id: String) -> [Color] {
        switch id {
        case "five_hour": return [Theme.rose, Theme.pink]
        case "seven_day": return [Theme.ember, Theme.red]
        default:          return [Theme.mint, Theme.green]
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("usage")
                    .font(.system(size: 12, weight: .heavy, design: .rounded))
                    .foregroundStyle(LinearGradient(colors: [Theme.pink, Theme.red],
                                                    startPoint: .leading, endPoint: .trailing))
                Spacer()
                iconButton(claude.loading ? "arrow.triangle.2.circlepath" : "arrow.clockwise",
                           active: false, help: "Refresh Claude usage") { claude.refresh() }
                if inMenu {
                    iconButton("macwindow", active: false, help: "Open in a window") {
                        openWindow(id: "main")
                        NSApp.activate()
                    }
                    iconButton("power", active: false, help: "Quit UsageMeter") {
                        NSApp.terminate(nil)
                    }
                } else {
                    iconButton(pinned ? "pin.fill" : "pin", active: pinned,
                               help: pinned ? "Unpin window" : "Keep on top") { pinned.toggle() }
                }
            }

            // Claude plan limits
            Card {
                Text("CLAUDE").font(labelFont).tracking(1.4).foregroundStyle(Theme.pink)
                if let status = claude.status {
                    Text(status).font(noteFont).foregroundStyle(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(claude.bars) { b in
                    MeterRow(label: b.label, fraction: b.pct / 100,
                             detail: String(format: "%.0f%%", b.pct),
                             note: resetText(b.resets),
                             colors: claudeColors(b.id))
                }
            }

            // This Mac (collapsible)
            Card {
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { macCollapsed.toggle() }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(Theme.dim)
                            .rotationEffect(.degrees(macCollapsed ? 0 : 90))
                        Text("CPU").font(labelFont).tracking(1.1).foregroundStyle(Theme.dim)
                        Spacer()
                        HStack(alignment: .firstTextBaseline, spacing: 1) {
                            Text(String(format: "%.0f", s.cpu * 100))
                                .font(.system(size: macCollapsed ? 11 : 17, weight: .semibold,
                                              design: .rounded).monospacedDigit())
                                .foregroundStyle(Theme.text)
                            Text("%").font(valueFont).foregroundStyle(Theme.pink)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(macCollapsed ? "Show CPU, memory, disk, network" : "Collapse")

                if !macCollapsed {
                    Group {
                        Sparkline(values: s.cpuHistory)
                        MeterRow(label: "Mem",
                                 fraction: Double(s.memUsed) / Double(max(s.memTotal, 1)),
                                 detail: "\(gb(s.memUsed))/\(gb(s.memTotal)) GB",
                                 colors: [Theme.mint, Theme.green])
                        MeterRow(label: "Disk",
                                 fraction: Double(s.diskUsed) / Double(max(s.diskTotal, 1)),
                                 detail: "\(gb(s.diskUsed))/\(gb(s.diskTotal)) GB",
                                 colors: [Theme.ember, Theme.red])
                        VStack(alignment: .leading, spacing: 3) {
                            netLine("arrow.down", rate(s.netIn), Theme.green)
                            netLine("arrow.up", rate(s.netOut), Theme.pink)
                        }
                    }
                    .transition(.opacity)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .padding(.top, inMenu ? 10 : 28) // windowed: room for the window buttons
        .frame(minWidth: inMenu ? 190 : 150, idealWidth: inMenu ? 190 : 168,
               maxWidth: inMenu ? 190 : .infinity,
               maxHeight: inMenu ? nil : .infinity, alignment: .top)
        .background(Theme.bg)
        .preferredColorScheme(.dark)
        .onAppear { if !inMenu { applyPin() } }
        .onChange(of: pinned) { if !inMenu { applyPin() } }
    }

    private func iconButton(_ name: String, active: Bool, help: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(active ? Theme.pink : Theme.dim)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func netLine(_ arrow: String, _ value: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: arrow).font(.system(size: 8, weight: .black)).foregroundStyle(color)
            Text(value).font(valueFont).foregroundStyle(Theme.text)
        }
    }

    private func applyPin() {
        DispatchQueue.main.async {
            // Only the standalone window, never the menu-bar panel.
            for w in NSApp.windows where !(w is NSPanel) && w.styleMask.contains(.titled) {
                w.level = pinned ? .floating : .normal
                w.isMovableByWindowBackground = true
                w.backgroundColor = NSColor(red: 0x0E/255, green: 0x0B/255, blue: 0x10/255, alpha: 1)
            }
        }
    }
}

/// Menu-bar icon: a gauge plus the current Claude session percentage.
struct MenuLabel: View {
    @EnvironmentObject var claude: ClaudeUsage
    var body: some View {
        if let b = claude.bars.first {
            Text("\(Image(systemName: "gauge.with.dots.needle.33percent")) \(Int(b.pct.rounded()))%")
        } else {
            Image(systemName: "gauge.with.dots.needle.33percent")
        }
    }
}

@main
struct UsageMeterApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var sampler = Sampler()
    @StateObject private var claude = ClaudeUsage()

    var body: some Scene {
        MenuBarExtra {
            ContentView(inMenu: true)
                .environmentObject(sampler)
                .environmentObject(claude)
        } label: {
            MenuLabel().environmentObject(claude)
        }
        .menuBarExtraStyle(.window)

        Window("Usage", id: "main") {
            ContentView()
                .environmentObject(sampler)
                .environmentObject(claude)
                .ignoresSafeArea()
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 168, height: 420)
        .defaultLaunchBehavior(.suppressed)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // Lives in the menu bar: closing the window must not quit the app.
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { false }
}

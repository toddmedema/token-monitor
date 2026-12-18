import SwiftUI
import AppKit
import Charts
import ServiceManagement

// MARK: - View models

struct ToolCount: Identifiable {
    let name: String
    let count: Int
    var id: String { name }
}

struct ModelView: Identifiable {
    let id: String
    var calls: Int = 0
    var tokens: Int = 0
    var reasoningTokens: Int = 0
    var avgTps: Double = 0
    var lastTps: Double = 0
    var lastCallTs: Int64 = 0
    var firstTs: Int64 = 0
    var valueUSD: Double = 0
    var active: Bool = false
    var topTools: [ToolCount] = []
    var hasUsage: Bool { calls > 0 }
    var thinkingFraction: Double { tokens > 0 ? Double(reasoningTokens) / Double(tokens) : 0 }
    var thinkingPct: Int { Int((thinkingFraction * 100).rounded()) }
    
    // From API (if known)
    var loadedContextLength: Int?
    var maxContextLength: Int?
    var quantization: String?
    var loaded: Bool = false
    
    var shortId: String { shortModelStatic(id) }
}

func shortModelStatic(_ id: String) -> String {
    id.split(separator: "/").last.map { String($0) } ?? id
}

/// A model pricing entry for the Settings UI
struct ModelPricing: Identifiable {
    var id: String
    var inputPerM: Double
    var outputPerM: Double
    var isDefault: Bool { id == "_default" }
}

// MARK: - Engine

/// What the menu bar item shows. Separate from `Engine` so that it can change
/// while the popover is closed without the popover being redrawn.
@MainActor
final class MenuBarState: ObservableObject {
    @Published private(set) var label = "○"
    @Published private(set) var help = "Bionic Token Monitor"

    func show(label: String, help: String) {
        // Only real changes: assigning redraws even for an equal value.
        if label != self.label { self.label = label }
        if help != self.help { self.help = help }
    }
}

@MainActor
final class Engine: ObservableObject {
    @Published var phase: LivePhase = .idle
    @Published var loadedModel = "—"
    @Published var loadedContext: Int?
    @Published var bionicOnline = false
    @Published var currentTps: Double = 0
    @Published var speedSub = "no calls yet"
    @Published var tokensToday = 0
    @Published var callsToday = 0
    @Published var tokensAll = 0
    @Published var valueUSD = 0.0
    @Published var avgTps: Double = 0
    @Published var daily: [(day: Date, tokens: Int)] = []
    @Published var recent: [RecentCall] = []
    @Published var models: [ModelView] = []
    @Published var allKnownModels: [ModelView] = []
    @Published var tokenizerBadge = "exact"
    @Published var hasData = false
    @Published var hasProject = false
    @Published var fatalError: String?
    @Published var tab = 0
    @Published var pulsing = false
    @Published var lastCallTs: Int64 = 0
    @Published var launchAtLoginEnabled = false
    @Published var launchAtLoginError: String?
    @Published var exportMsg: String?
    @Published var genSecToday = 0.0
    @Published var peakTpsToday = 0.0
    @Published var combinedTpsToday = 0.0
    @Published var topModelToday = ""
    @Published var topModelTokensToday = 0
    @Published var contextLoaded: Int?
    @Published var contextMax: Int?
    @Published var contextUsed: Int?

    var avgTpsToday: Double { genSecToday > 0 ? Double(tokensToday) / genSecToday : 0 }

    var scanner: Scanner
    private let api: LiveAPI
    private let serverLog: ServerLog
    private let activity: EngineActivity
    /// The model engine was working the GPU at the last reading.
    var engineBusy = false
    private var live = LiveModel(data: nil)
    private var started = false
    let menuBar = MenuBarState()
    private(set) var popoverShown = false
    private weak var popover: NSWindow?
    private var lastScan: ScanResult?

    init() {
        let config = Config.load()
        self.scanner = Scanner(config: config)
        self.api = LiveAPI(base: config.apiBase)
        self.serverLog = ServerLog(bionicRoot: config.resolvedBionicRoot)
        self.activity = EngineActivity(bionicRoot: config.resolvedBionicRoot)
    }

    var statusText: String { phase.label }

    func start() {
        guard !started else { return }
        started = true
        refreshLaunchAtLogin()
        _ = activity.sample()   // the starting point for the next reading
        // A state write held back by the save interval must not be lost on quit.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { _ in
            MainActor.assumeIsolated { self.scanner.saveIfUnsaved() }
        }
        scanTick()
        // Every 1.5 s: incremental journal scan
        Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in
            Task { @MainActor in self.scanTick() }
        }
        // Dot pulse while generating (0.7 s period)
        Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { _ in
            Task { @MainActor in
                // Assigning redraws the views even when the value stays the same.
                if self.popoverShown && self.phase == .generating { self.pulsing.toggle() }
                else if self.pulsing { self.pulsing = false }
            }
        }
        // Every 3 s: engine GPU use, live model API + server-log activity (API calls)
        Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { _ in
            Task { @MainActor in
                self.engineBusy = self.activity.sample()
                self.serverLog.poll()
                self.live = await self.api.poll()
                if self.popoverShown { self.publishHeader() }
            }
        }
    }

    func scanTick() {
        checkPopover()   // in case a visibility notification was missed
        let r = scanner.scan()
        scanner.saveIfDue(changed: r.changed)
        lastScan = r
        publish(r)
    }

    func rescan() {
        scanner.clearState()
        scanTick()
    }

    func openConfig() {
        Config.writeTemplateIfNeeded()
        NSWorkspace.shared.open(URL(fileURLWithPath: Paths.configFile))
    }

    // MARK: popover visibility

    /// Follow the window that holds the popover's content.
    func follow(popover window: NSWindow) {
        guard window !== popover else { return }
        popover = window
        NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { _ in MainActor.assumeIsolated { self.checkPopover() } }
        // It is about to be shown, though the window may not say so yet.
        setPopoverShown(true)
    }

    private func checkPopover() {
        if let popover { setPopoverShown(popover.isVisible) }
    }

    func setPopoverShown(_ shown: Bool) {
        guard shown != popoverShown else { return }
        popoverShown = shown
        // Catch up on what was held back while it was closed.
        if shown, let lastScan { publish(lastScan) }
    }

    // MARK: publishing

    private func publish(_ r: ScanResult) {
        // API-driven calls (e.g. VS Code Copilot via the LM Studio base URL)
        // never write journal entries, so the journal-derived stats miss
        // them. The server log captures every request — fold the API-only
        // completions in (deduped against the journal) before publishing.
        let stats = scanner.mergeApiCompletions(r.stats, completions: serverLog.completions)
        let spans = ServerLog.mergeSpans(log: serverLog.spans, journal: r.spans)
        // The journal and log only show a long request starting, so a working
        // engine counts however long ago that was.
        let nowPhase = serverLog.generating || engineBusy ? .generating : r.phase
        let average = stats.totalGenSec > 0 ? Double(stats.totalTokens) / stats.totalGenSec : 0
        let head = headline(stats, spans: spans, average: average)
        menuBar.show(
            label: Engine.menuText(hasData: stats.hasData, phase: nowPhase,
                                   tps: head.tps, lastCallTs: head.lastCallTs),
            help: "Bionic Token Monitor · Tokens today: " + Engine.fmtInt(stats.tokensToday)
                + " · " + nowPhase.label)
        // SwiftUI redraws a closed popover too, so it hears nothing until it opens.
        guard popoverShown else { return }

        fatalError = r.error
        hasData = stats.hasData
        hasProject = r.hasProject
        tokensToday = stats.tokensToday
        callsToday = stats.callsToday
        contextUsed = stats.contextUsed
        tokensAll = stats.totalTokens
        valueUSD = stats.valueUSD
        avgTps = average
        daily = stats.daily
        recent = stats.recent
        phase = nowPhase
        currentTps = head.tps
        speedSub = head.sub
        lastCallTs = head.lastCallTs
        genSecToday = stats.genSecToday
        peakTpsToday = stats.peakTpsToday
        combinedTpsToday = ServerLog.combinedTpsToday(spans)
        if let top = stats.modelTokensToday.max(by: { $0.value < $1.value }) {
            topModelToday = top.key
            topModelTokensToday = top.value
        } else {
            topModelToday = ""
            topModelTokensToday = 0
        }
        tokenizerBadge = r.stats.estTokens == 0 ? "exact" : "~est."

        let active = Set(live.loaded.map { $0.id })
        
        // Build usage-based models
        var usageModels: [String: ModelView] = [:]
        for (modelId, m) in stats.byModel {
            usageModels[modelId] = ModelView(
                id: modelId,
                calls: m.calls,
                tokens: m.tokens,
                reasoningTokens: m.reasoningTokens,
                avgTps: m.genSec > 0 ? Double(m.tokens) / m.genSec : 0,
                lastTps: m.lastCallTps,
                lastCallTs: m.lastTs,
                firstTs: m.firstTs,
                valueUSD: Double(m.tokens) / 1_000_000 * scanner.config.outputPerM(modelId),
                active: active.contains(modelId),
                topTools: m.tools.sorted { $0.value > $1.value }
                    .prefix(3)
                    .map { ToolCount(name: $0.key, count: $0.value) })
        }

        // Merge with API-known models (even if no usage yet)
        var allModels: [String: ModelView] = usageModels
        for item in live.loaded {
            let id = item.id
            if var mv = allModels[id] {
                // Has usage, just update API info
                mv.loadedContextLength = item.loadedContextLength
                mv.maxContextLength = item.maxContextLength
                mv.quantization = item.quantization
                mv.loaded = true
                mv.active = active.contains(id)
                allModels[id] = mv
            } else {
                // New from API, no usage
                allModels[id] = ModelView(
                    id: id,
                    active: active.contains(id),
                    loadedContextLength: item.loadedContextLength,
                    maxContextLength: item.maxContextLength,
                    quantization: item.quantization,
                    loaded: true)
            }
        }

        // Sort: active first, then by last usage, then alphabetical
        let sortedModels = allModels.values.sorted { a, b in
            let aa = a.active ? 0 : 1
            let bb = b.active ? 0 : 1
            if aa != bb { return aa < bb }
            if a.hasUsage && b.hasUsage { return a.lastCallTs > b.lastCallTs }
            if a.hasUsage { return true }
            if b.hasUsage { return false }
            return a.id < b.id
        }

        models = sortedModels
        allKnownModels = sortedModels
        syncPricing()
        publishHeader()
    }

    /// The speed the menu bar and the top of the popover show, with its caption.
    /// The newest finished data stays up while further requests are generating.
    private func headline(_ stats: Stats, spans: [ServerLog.Span], average: Double)
        -> (tps: Double, sub: String, lastCallTs: Int64) {
        let journalCall = stats.recent.first { $0.tps > 0 }
        let journalTs = journalCall?.ts ?? 0
        let apiTs = serverLog.lastCompletion.map { Int64($0.ts.timeIntervalSince1970 * 1000) } ?? 0
        let lastTs = stats.latestCall?.ts ?? 0
        if let latest = ServerLog.latestCombined(spans) {
            let ts = Int64(latest.end.timeIntervalSince1970 * 1000)
            return (latest.tps, "combined, last 5 min · " + Engine.timeAgo(ts), max(lastTs, ts))
        } else if apiTs > journalTs, let c = serverLog.lastCompletion, c.tps > 0 {
            // No generation windows to combine: show the newest single call,
            // from the journal (Bionic UI) or the server log (API).
            return (c.tps, "last call (API) · " + Engine.timeAgo(apiTs), lastTs)
        } else if let l = journalCall {
            return (l.tps, "last call · " + Engine.timeAgo(l.ts), lastTs)
        } else if average > 0 {
            return (average, "avg (all-time)", lastTs)
        }
        return (0, "no calls yet", lastTs)
    }

    /// Auto-detect: make sure every model we know about (used or loaded)
    /// has a pricing entry pre-filled with the default price, so the Model
    /// Pricing list is never empty. Existing entries are never overwritten,
    /// so user edits always win.
    private func syncPricing() {
        guard let dp = scanner.config.defaultPricing else { return }
        var config = scanner.config
        var changed = false
        for m in allKnownModels where m.id != "api" && config.pricing[m.id] == nil {
            config.pricing[m.id] = dp
            changed = true
        }
        if changed {
            Config.save(config)
            scanner.config = config
        }
    }

    private func publishHeader() {
        bionicOnline = live.online
        guard bionicOnline, let item = bestLoaded() else {
            loadedModel = bionicOnline ? "no LLM loaded" : "Bionic offline"
            loadedContext = nil
            contextLoaded = nil
            contextMax = nil
            return
        }
        loadedModel = Engine.shortModel(item.id)
        loadedContext = item.loadedContextLength ?? item.maxContextLength
        contextLoaded = item.loadedContextLength
        contextMax = item.maxContextLength
    }

    /// Prefer the loaded model with the most recent usage; else the first loaded one.
    private func bestLoaded() -> LiveModel.Item? {
        let loaded = live.loaded
        guard !loaded.isEmpty else { return nil }
        var best: LiveModel.Item?
        var bestTs: Int64 = 0
        for it in loaded {
            let ts = models.first { $0.id == it.id }?.lastCallTs ?? 0
            if ts > bestTs {
                bestTs = ts
                best = it
            }
        }
        return best ?? loaded.first
    }

    private static func menuText(hasData: Bool, phase: LivePhase,
                                 tps: Double, lastCallTs: Int64) -> String {
        guard hasData else { return "○" }
        // When idle and the last call is more than 60 s old, show "idle"
        // instead of a stale speed number.
        let idleStale = phase == .idle && lastCallTs > 0
            && (Date().timeIntervalSince1970 * 1000 - Double(lastCallTs)) / 1000 > 60
        let num: String
        if tps > 0 && !idleStale {
            num = String(format: "%.1f t/s", tps)
        } else if phase == .generating {
            num = "…"   // nothing finished yet
        } else {
            num = idleStale ? "idle" : "—"
        }
        switch phase {
        case .generating: return "⚡︎ " + num
        case .toolRunning: return "⚙︎ " + num
        case .idle: return "● " + num
        }
    }

    // MARK: launch at login

    func refreshLaunchAtLogin() {
        launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
    }

    func setLaunchAtLogin(_ on: Bool) {
        launchAtLoginError = nil
        do {
            let svc = SMAppService.mainApp
            if on {
                if svc.status != .enabled { try svc.register() }
            } else if svc.status == .enabled {
                try svc.unregister()
            }
        } catch {
            launchAtLoginError = error.localizedDescription
        }
        refreshLaunchAtLogin()
    }

    // MARK: data export

    func exportData() {
        let now = Date()
        let iso = ISO8601DateFormatter()
        let stats: [String: Any] = [
            "app": "Bionic Token Monitor",
            "version": (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0",
            "exportedAt": iso.string(from: now),
            "tokensToday": tokensToday,
            "tokensAll": tokensAll,
            "estValueUSD": valueUSD,
            "avgTps": avgTps,
            "combinedTpsToday": combinedTpsToday,
            "currentTps": currentTps,
            "phase": phase.rawValue,
            "daily": daily.map { ["day": iso.string(from: $0.day), "tokens": $0.tokens] },
            "recentCalls": recent.map { ["ts": $0.ts, "model": $0.model, "tokens": $0.tokens, "tps": $0.tps] },
            "byModel": models.map { m -> [String: Any] in
                ["id": m.id,
                 "calls": m.calls,
                 "tokens": m.tokens,
                 "reasoningTokens": m.reasoningTokens,
                 "avgTps": m.avgTps,
                 "estValueUSD": m.valueUSD,
                 "firstTs": m.firstTs,
                 "lastTs": m.lastCallTs,
                 "topTools": m.topTools.map { "\($0.name):\($0.count)" }]
            }
        ]
        do {
            let json = try JSONSerialization.data(withJSONObject: stats, options: [.prettyPrinted])
            let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory())
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd-HHmmss"
            let url = desktop.appendingPathComponent("token-monitor-" + f.string(from: now) + ".json")
            try json.write(to: url)
            exportMsg = "Exported: " + url.lastPathComponent
        } catch {
            exportMsg = "Export failed: " + error.localizedDescription
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            self.exportMsg = nil
        }
    }

    // MARK: helpers

    static func shortModel(_ id: String) -> String {
        id.split(separator: "/").last.map { String($0) } ?? id
    }

    static func timeAgo(_ ts: Int64) -> String {
        let s = max(0, (Int64(Date().timeIntervalSince1970 * 1000) - ts) / 1000)
        if s < 60 { return "\(s) s ago" }
        if s < 3600 { return "\(s / 60) m ago" }
        if s < 86400 { return "\(s / 3600) h ago" }
        return "\(s / 86400) d ago"
    }

    static func fmtInt(_ n: Int) -> String {
        n.formatted(.number.grouping(.automatic))
    }

    static let hmFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    static let dateFormatterFull: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    static func timeHM(_ ts: Int64) -> String {
        hmFormatter.string(from: Date(timeIntervalSince1970: Double(ts) / 1000))
    }

    static func dateStr(_ ts: Int64) -> String {
        guard ts > 0 else { return "—" }
        return dateFormatterFull.string(from: Date(timeIntervalSince1970: Double(ts) / 1000))
    }

    static func fmtDuration(_ s: Double) -> String {
        guard s > 0 else { return "—" }
        let t = Int(s.rounded())
        if t < 60 { return "\(t)s" }
        if t < 3600 { return "\(t / 60)m \(t % 60)s" }
        return "\(t / 3600)h \(t / 60 % 60)m"
    }
}
// MARK: - App

struct MenuBarLabel: View {
    let engine: Engine
    @ObservedObject private var menuBar: MenuBarState

    init(engine: Engine) {
        self.engine = engine
        _menuBar = ObservedObject(wrappedValue: engine.menuBar)
    }

    var body: some View {
        // The label view lives as long as the app does, so starting the
        // engine here (idempotent) means the menu bar updates even when the
        // widget window has never been opened (e.g. after auto-start at login).
        Text(menuBar.label)
            .help(menuBar.help)
            .task { engine.start() }
    }
}

struct TokenMonitorApp: App {
    @StateObject private var engine = Engine()

    var body: some Scene {
        MenuBarExtra {
            ContentView(engine: engine)
                .frame(width: 420, height: 560)
        } label: {
            MenuBarLabel(engine: engine)
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - Content

struct ContentView: View {
    @ObservedObject var engine: Engine

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            // Fixed slot: content gets exactly the remaining height and is top-aligned.
            // If a tab's content is too tall it clips at the bottom instead of
            // overflowing the layout and pushing the tab bar off-screen.
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PopoverProbe(engine: engine))
        .task { engine.start() }
    }

    // Tab bar: four explicit buttons, whole area clickable,
    // plus window actions (recalculate / quit) as icons at the top right.
    private var tabBar: some View {
        HStack(spacing: 0) {
            tabButton(0, "Overview")
            tabButton(1, "Models")
            tabButton(2, "Settings")
            tabButton(3, "About")
            HStack(spacing: 2) {
                TabIconButton(systemName: "arrow.clockwise", help: "Recalculate all metrics") {
                    engine.rescan()
                }
                TabIconButton(systemName: "power", help: "Quit Bionic Token Monitor") {
                    NSApplication.shared.terminate(nil)
                }
            }
            .padding(.trailing, 10)
        }
        .frame(height: 40)
        .frame(maxWidth: .infinity)
        .background(Color(.windowBackgroundColor))
    }

    private func tabButton(_ index: Int, _ title: String) -> some View {
        Button {
            engine.tab = index
        } label: {
            Text(title)
                .font(.system(size: 13, weight: engine.tab == index ? .semibold : .regular))
                .foregroundColor(engine.tab == index ? .blue : .secondary)
                // Full cell: the whole 40pt-tall, 1/4-width area is clickable,
                // not just the text.
                .frame(maxWidth: .infinity, minHeight: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(engine.tab == index ? Color.blue.opacity(0.10) : Color.clear)
    }

    @ViewBuilder
    private var content: some View {
        if engine.tab == 0 {
            OverviewView(engine: engine)
        } else if engine.tab == 1 {
            ModelsView(engine: engine)
        } else if engine.tab == 2 {
            SettingsView(engine: engine)
        } else {
            AboutView(engine: engine)
        }
    }
}

/// Tells the engine which window the popover content is in.
struct PopoverProbe: NSViewRepresentable {
    let engine: Engine

    final class ProbeView: NSView {
        var engine: Engine?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, let engine else { return }
            // Later: SwiftUI is mid-update here, when publishing isn't allowed.
            Task { @MainActor in engine.follow(popover: window) }
        }
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.engine = engine
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {}
}

// MARK: - Card helper

struct AppCard<Content: View>: View {
    let content: Content
    
    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }
    
    var body: some View {
        content
            .padding(10)
            .background(Color(.windowBackgroundColor).opacity(0.5))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.gray.opacity(0.2), lineWidth: 1)
            )
            .background(Color(.windowBackgroundColor).opacity(0.2), in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Overview

class TimeRangeState: ObservableObject {
    @Published var selected: TimeRange = .daily
}

enum TimeRange: String, CaseIterable {
    case daily = "Daily"
    case weekly = "Weekly"
    case monthly = "Monthly"
    case yearly = "Yearly"
    
    var label: String { rawValue }

    /// Calendar unit used for bucketing + chart bars.
    var unit: Calendar.Component {
        switch self {
        case .daily: return .day
        case .weekly: return .weekOfYear
        case .monthly: return .month
        case .yearly: return .year
        }
    }

    /// How many buckets to show.
    var periods: Int {
        switch self {
        case .daily: return 14
        case .weekly: return 14
        case .monthly: return 12
        case .yearly: return 5
        }
    }
}

struct OverviewView: View {
    @ObservedObject var engine: Engine
    @StateObject private var timeRangeState = TimeRangeState()

    private let cardColumns = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if let err = engine.fatalError {
                    errorBanner(err)
                }
                if !engine.hasData {
                    emptyState
                } else {
                    heroRow
                    statsCard
                    if !engine.daily.allSatisfy({ $0.tokens == 0 }) {
                        sparklineCard
                    }
                    if !engine.recent.isEmpty {
                        recentCallsCard
                    }
                }
            }
            .padding(10)
        }
    }

    private var heroRow: some View {
        AppCard {
            HStack(spacing: 16) {
                // Left: hero metric (current speed)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text("current speed")
                            .foregroundStyle(.tertiary)
                        if engine.phase == .generating {
                            Circle()
                                .fill(.blue)
                                .frame(width: 6, height: 6)
                                .opacity(engine.pulsing ? 1 : 0.4)
                            Text("generating")
                                .foregroundStyle(.blue)
                        }
                    }
                    .font(.system(size: 9, weight: .semibold))
                    .textCase(.uppercase)
                    if engine.phase == .generating && engine.currentTps == 0 {
                        Text("Generating…")
                            .font(.system(size: 26, weight: .bold, design: .rounded))
                            .foregroundStyle(.blue)
                            .opacity(engine.pulsing ? 1 : 0.4)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(engine.currentTps, format: .number.precision(.fractionLength(1)))
                                .font(.system(size: 40, weight: .bold, design: .rounded).monospacedDigit())
                            Text("tok/s")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(engine.speedSub)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .help("Tokens from all requests finished in the 5 minutes up to the newest one, divided by the time at least one was running, so parallel requests add up. Updates as requests finish.")
                
                Spacer()
                
                // Right: common "Today" header + four today metrics
                VStack(alignment: .trailing, spacing: 4) {
                    Text("today")
                        .font(.system(size: 9, weight: .semibold))
                        .textCase(.uppercase)
                        .foregroundStyle(.tertiary)
                    HStack(spacing: 4) {
                        Text("Avg speed")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(engine.avgTpsToday > 0 ? String(format: "%.1f t/s", engine.avgTpsToday) : "—")
                            .font(.system(size: 14, weight: .semibold).monospacedDigit())
                    }
                    HStack(spacing: 4) {
                        Text("Combined speed")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(engine.combinedTpsToday > 0 ? String(format: "%.1f t/s", engine.combinedTpsToday) : "—")
                            .font(.system(size: 14, weight: .semibold).monospacedDigit())
                    }
                    .help("Tokens from all of today's finished requests, divided by the time at least one was running, so parallel requests add up.")
                    HStack(spacing: 4) {
                        Text("Peak speed")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(engine.peakTpsToday > 0 ? String(format: "%.1f t/s", engine.peakTpsToday) : "—")
                            .font(.system(size: 14, weight: .semibold).monospacedDigit())
                    }
                    HStack(spacing: 4) {
                        Text("Run time")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(engine.genSecToday > 0 ? Engine.fmtDuration(engine.genSecToday) : "—")
                            .font(.system(size: 14, weight: .semibold).monospacedDigit())
                    }
                }
            }
        }
    }

    private var statsCard: some View {
        AppCard {
            LazyVGrid(columns: cardColumns, spacing: 8) {
                StatCard(title: "Tokens today", value: Engine.fmtInt(engine.tokensToday), icon: "number")
                StatCard(title: "Tokens (all)", value: Engine.fmtInt(engine.tokensAll), icon: "square.stack.3d.up")
                StatCard(title: "Est. $ value", value: "$" + String(format: "%.2f", engine.valueUSD), icon: "dollarsign.circle")
                StatCard(title: "Calls today",
                         value: Engine.fmtInt(engine.callsToday),
                         icon: "text.bubble")
                topModelCell
                StatCard(title: "Run time today",
                         value: engine.genSecToday > 0 ? Engine.fmtDuration(engine.genSecToday) : "—",
                         icon: "clock")
            }
        }
    }

    // Icon cell: top model used today. The full value (model id, tokens,
    // share of today) is revealed on hover.
    private var topModelCell: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(engine.topModelToday.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.blue))
                    .frame(width: 12, alignment: .center)
                Text("Top model")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Text(engine.topModelToday.isEmpty ? "—" : Engine.shortModel(engine.topModelToday))
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(engine.topModelToday.isEmpty
              ? "No calls today"
              : engine.topModelToday + " · " + Engine.fmtInt(engine.topModelTokensToday)
                + " tokens · " + topModelPctStr + "% of today")
    }

    private var topModelPctStr: String {
        guard engine.tokensToday > 0 else { return "0" }
        return String(Int((Double(engine.topModelTokensToday) / Double(engine.tokensToday) * 100).rounded()))
    }

    private var sparklineCard: some View {
        AppCard {
            VStack(alignment: .center, spacing: 6) {
                // Simple radio-group style switcher: plain static segments,
                // no native segmented control, no selection spring animations.
                HStack(spacing: 3) {
                    ForEach(TimeRange.allCases, id: \.self) { tr in
                        Text(tr.label)
                            .font(.system(size: 11, weight: timeRangeState.selected == tr ? .semibold : .regular))
                            .foregroundColor(timeRangeState.selected == tr ? .white : .secondary)
                            .frame(width: 52)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(timeRangeState.selected == tr ? Color.blue : Color.gray.opacity(0.15))
                            )
                            .contentShape(Rectangle())
                            .onTapGesture { selectRange(tr) }
                    }
                }
                Chart(timeRangeData, id: \.day) { d in
                    BarMark(x: .value("Period", d.day, unit: timeRangeState.selected.unit), y: .value("Tokens", d.tokens))
                        .foregroundStyle(.tint)
                }
                .chartXAxis {
                    if timeRangeState.selected == .daily {
                        AxisMarks(values: .stride(by: .day, count: 5))
                    } else {
                        AxisMarks()
                    }
                }
                // Flexible height: absorbs layout pressure so the tab
                // always fits the window without scrolling.
                .frame(minHeight: 30, maxHeight: 70)
                // No animation when the data / range changes: instant switch.
                .transaction { $0.animation = nil }
            }
        }
    }

    // Instant, animation-free selection (radio button behaviour).
    private func selectRange(_ tr: TimeRange) {
        guard timeRangeState.selected != tr else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            timeRangeState.selected = tr
        }
    }

    /// Buckets the raw daily entries into calendar periods (day / week /
    /// month / year), sums tokens per bucket, and keeps the most recent
    /// `periods` buckets. This is what actually makes the Daily/Weekly/
    /// Monthly/Yearly switch change the graph.
    private var timeRangeData: [(day: Date, tokens: Int)] {
        let calendar = Calendar.current
        return aggregate(unit: timeRangeState.selected.unit,
                         periods: timeRangeState.selected.periods,
                         calendar: calendar,
                         now: Date())
    }

    private func aggregate(unit: Calendar.Component, periods: Int, calendar: Calendar, now: Date) -> [(day: Date, tokens: Int)] {
        var buckets: [Date: Int] = [:]
        for entry in engine.daily {
            guard let interval = calendar.dateInterval(of: unit, for: entry.day) else { continue }
            buckets[interval.start, default: 0] += entry.tokens
        }
        guard let cutoff = calendar.date(byAdding: unit, value: -periods, to: now) else { return [] }
        return buckets
            .filter { $0.key >= cutoff }
            .sorted { $0.key < $1.key }
            .map { (day: $0.key, tokens: $0.value) }
    }

    private var recentCallsCard: some View {
        AppCard {
            VStack(alignment: .leading, spacing: 6) {
                Text("Recent calls")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                // Column headers — widths mirror the rows below so they line up.
                HStack(spacing: 6) {
                    Text("SPEED").frame(width: 58, alignment: .leading)
                    Text("TOKENS").frame(width: 66, alignment: .leading)
                    Text("MODEL").frame(maxWidth: .infinity, alignment: .leading)
                    Text("DURATION").frame(width: 50, alignment: .leading)
                    Text("TIME").frame(width: 38, alignment: .trailing)
                }
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
                ForEach(Array(engine.recent.prefix(3))) { c in
                    HStack(spacing: 6) {
                        Text(c.tps > 0 ? String(format: "%.1f t/s", c.tps) : "—")
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(.primary)
                            .frame(width: 58, alignment: .leading)
                        Text(Engine.fmtInt(c.tokens) + " tok")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(width: 66, alignment: .leading)
                        Text(Engine.shortModel(c.model))
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(c.gap > 0 && c.gap <= engine.scanner.config.maxGapSecondsForSpeed
                             ? Engine.fmtDuration(c.gap) : "—")
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 50, alignment: .leading)
                        Text(Engine.timeHM(c.ts))
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .frame(width: 38, alignment: .trailing)
                    }
                    .padding(4)
                    .background(Color.gray.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                }
            }
        }
    }

    private var emptyState: some View {
        AppCard {
            VStack(spacing: 8) {
                Image(systemName: "chart.line.uptrend.xyaxis")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
                Text(engine.hasProject
                     ? "No assistant calls found yet."
                     : "No sessions found — is Bionic installed?\nRun: TokenMonitor --doctor")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 12)
        }
    }

    private func errorBanner(_ err: String) -> some View {
        AppCard {
            Text(err)
                .font(.system(size: 11))
                .foregroundStyle(.red)
        }
    }
}

struct StatCard: View {
    let title: String
    let value: String
    var icon: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 12, alignment: .center)
                }
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Text(value)
                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Tab icon button

struct TabIconButton: View {
    let systemName: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(help)
    }
}

// MARK: - Models View

struct ModelsView: View {
    @ObservedObject var engine: Engine
    @StateObject private var expandedState = ExpandedModelsState()

    var body: some View {
        if engine.allKnownModels.isEmpty {
            VStack {
                Image(systemName: "cpu")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                    .padding(.top, 16)
                Text(engine.hasProject
                     ? "No models with usage yet."
                     : "No sessions found — is Bionic installed?\nRun: TokenMonitor --doctor")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // Scrollable: the model list grows with every model Bionic has seen.
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(engine.allKnownModels) { m in
                        ModelAccordion(model: m, isExpanded: expandedState.isExpanded(m.id), onToggle: { expandedState.toggle(m.id) })
                    }
                }
                .padding(12)
            }
        }
    }
}

// MARK: - Model Accordion

struct ModelAccordion: View {
    let model: ModelView
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Header — fully clickable
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    onToggle()
                }
            } label: {
                modelHeader
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            
            // Expanded details
            if isExpanded {
                Divider()
                    .padding(.horizontal, 12)
                modelDetails
                    .padding(12)
            }
        }
        .background(Color(.windowBackgroundColor).opacity(0.5))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.gray.opacity(0.2), lineWidth: 1)
        )
        .background(Color(.windowBackgroundColor).opacity(0.2), in: RoundedRectangle(cornerRadius: 10))
    }

    private var modelHeader: some View {
        HStack(spacing: 10) {
            // Expand/collapse chevron
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 16)
            
            // Model name and stats
            VStack(alignment: .leading, spacing: 2) {
                Text(model.shortId)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                if model.hasUsage {
                    Text(Engine.fmtInt(model.calls) + " calls · " + Engine.fmtInt(model.tokens) + " tok")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    Text("No usage yet")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
            
            Spacer()
            
            // Badges
            if model.active {
                VStack(alignment: .trailing, spacing: 3) {
                    Text("active")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.green.opacity(0.15), in: Capsule())
                        .foregroundStyle(.green)
                    if model.loaded {
                        Text("loaded")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.blue.opacity(0.15), in: Capsule())
                            .foregroundStyle(.blue)
                    }
                }
            }
        }
        .padding(10)
    }

    private var modelDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Stats grid
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 5) {
                    detailRow("Calls", Engine.fmtInt(model.calls))
                    detailRow("Output tokens", Engine.fmtInt(model.tokens))
                    if model.reasoningTokens > 0 {
                        detailRow("Reasoning tokens", Engine.fmtInt(model.reasoningTokens))
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 5) {
                    detailRow("Avg speed", model.avgTps > 0 ? String(format: "%.1f t/s", model.avgTps) : "—")
                    detailRow("Last speed", model.lastTps > 0 ? String(format: "%.1f t/s", model.lastTps) : "—")
                    detailRow("Est. $ value", "$" + String(format: "%.2f", model.valueUSD))
                }
            }
            
            
            // Dates
            if model.hasUsage {
                HStack {
                    detailRow("First used", Engine.dateStr(model.firstTs))
                    Spacer()
                    detailRow("Last used", Engine.dateStr(model.lastCallTs))
                }
            }
            
            // Top tools
            if !model.topTools.isEmpty {
                Text("Top tools: " + model.topTools.map { "\($0.name) (\($0.count))" }
                    .joined(separator: ", "))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            
        }
    }
    
    private func detailRow(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            Text(v)
                .font(.system(size: 11).monospacedDigit())
        }
    }
}

// MARK: - Expanded models state

class ExpandedModelsState: ObservableObject {
    @Published var expanded: Set<String> = []
    
    func toggle(_ id: String) {
        if expanded.contains(id) {
            expanded.remove(id)
        } else {
            expanded.insert(id)
        }
    }
    
    func isExpanded(_ id: String) -> Bool {
        expanded.contains(id)
    }
}

// MARK: - Settings View

class SettingsState: ObservableObject {
    @Published var showAddModel = false
    @Published var editingModelId: String?
    @Published var searchQuery = ""
}

struct SettingsView: View {
    @ObservedObject var engine: Engine
    @StateObject private var settings = SettingsState()

    private var filteredModels: [ModelPricing] {
        let config = engine.scanner.config
        var models = config.pricing.map { ModelPricing(id: $0.key, inputPerM: $0.value.inputPerM, outputPerM: $0.value.outputPerM) }
        if !settings.searchQuery.isEmpty {
            models = models.filter { $0.id.localizedCaseInsensitiveContains(settings.searchQuery) }
        }
        models.sort { $0.id < $1.id }
        return models
    }

    var body: some View {
        // Scrollable: the pricing list grows with every added model,
        // so the card stack can exceed the window height.
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                loginItemCard
                defaultPricingCard
                modelPricingCard
                advancedCard
                actionsCard
            }
            .padding(12)
        }
        .onChange(of: engine.scanner.config) { _ in
            Config.save(engine.scanner.config)
        }
        .sheet(isPresented: $settings.showAddModel) {
            AddModelSheet(engine: engine)
        }
        .sheet(isPresented: Binding(
            get: { settings.editingModelId != nil },
            set: { if !$0 { settings.editingModelId = nil } }
        )) {
            if let id = settings.editingModelId {
                if let mp = engine.scanner.config.pricing[id] {
                    EditModelSheet(engine: engine, modelId: id, inputPrice: mp.inputPerM, outputPrice: mp.outputPerM)
                }
            }
        }
    }

    private var loginItemCard: some View {
        AppCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Start at Login")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Launch Bionic Token Monitor when your Mac starts")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { engine.launchAtLoginEnabled },
                        set: { engine.setLaunchAtLogin($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                if let err = engine.launchAtLoginError {
                    HStack(spacing: 6) {
                        Text(err)
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                        Button("Open Login Items") {
                            if let u = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                                NSWorkspace.shared.open(u)
                            }
                        }
                        .font(.system(size: 10))
                        .buttonStyle(.link)
                    }
                }
            }
        }
    }

    private var defaultPricingCard: some View {
        AppCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("Default Pricing")
                    .font(.system(size: 13, weight: .semibold))
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Input tokens")
                            .font(.system(size: 11))
                        Text("Output tokens")
                            .font(.system(size: 11))
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 3) {
                        TextField("Per 1M tokens", value: Binding(
                            get: { engine.scanner.config.defaultPricing?.inputPerM ?? 0 },
                            set: { value in
                                if var dp = engine.scanner.config.defaultPricing {
                                    dp.inputPerM = value
                                    engine.scanner.config.defaultPricing = dp
                                }
                            }
                        ), format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 110)
                        TextField("Per 1M tokens", value: Binding(
                            get: { engine.scanner.config.defaultPricing?.outputPerM ?? 0 },
                            set: { value in
                                if var dp = engine.scanner.config.defaultPricing {
                                    dp.outputPerM = value
                                    engine.scanner.config.defaultPricing = dp
                                }
                            }
                        ), format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 110)
                    }
                }
            }
        }
    }

    private var modelPricingCard: some View {
        AppCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("Model Pricing")
                    .font(.system(size: 13, weight: .semibold))
                HStack(spacing: 10) {
                    TextField("Search models...", text: $settings.searchQuery)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: .infinity)
                    Button("Add Model") { settings.showAddModel = true }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }

                if filteredModels.isEmpty {
                    Text(settings.searchQuery.isEmpty ? "No custom pricing set yet.\nAdd models to get started."
                                            : "No models match '\(settings.searchQuery)'")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(20)
                } else {
                    VStack(spacing: 5) {
                        ForEach(filteredModels) { mp in
                            modelPricingRow(mp)
                        }
                    }
                }
            }
        }
    }

    private var advancedCard: some View {
        AppCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("Advanced")
                    .font(.system(size: 13, weight: .semibold))
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Max gap for speed calc (sec)")
                            .font(.system(size: 11))
                        Spacer()
                        TextField("", value: $engine.scanner.config.maxGapSecondsForSpeed, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                    }
                    HStack {
                        Text("Max plausible speed (t/s)")
                            .font(.system(size: 11))
                            .help("Speed ceiling used to detect impossible readings. Journal entries written in millisecond batches (session replay/flush) would otherwise produce fake speeds in the millions; entries that would exceed this speed are excluded from peak, averages and run time. Default 1000 t/s. Raise it if you run small models on a very fast Mac (e.g. 256 GB memory) and see '—' where a speed should be; lower it only if impossible spikes still appear.")
                        Spacer()
                        TextField("", value: $engine.scanner.config.maxPlausibleTps, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                    }
                    Toggle("Include sub-sessions", isOn: $engine.scanner.config.includeSubSessions)
                }
            }
        }
    }

    private var actionsCard: some View {
        AppCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("Actions")
                    .font(.system(size: 13, weight: .semibold))
                VStack(spacing: 6) {
                    Button("Rescan Journal") { engine.rescan() }
                        .frame(maxWidth: .infinity)
                    Button("Open Config File") { engine.openConfig() }
                        .frame(maxWidth: .infinity)
                    Button("Export Data (JSON → Desktop)") { engine.exportData() }
                        .frame(maxWidth: .infinity)
                    if let msg = engine.exportMsg {
                        Text(msg)
                            .font(.system(size: 10))
                            .foregroundStyle(.green)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func modelPricingRow(_ mp: ModelPricing) -> some View {
        HStack(spacing: 8) {
            Text(mp.id)
                .font(.system(size: 11))
                .lineLimit(1)
            Spacer()
            Text("In: $" + String(format: "%.2f", mp.inputPerM))
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
            Text("Out: $" + String(format: "%.2f", mp.outputPerM))
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
            Button(action: { settings.editingModelId = mp.id }) {
                Image(systemName: "pencil")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            Button(action: {
                var config = engine.scanner.config
                config.pricing[mp.id] = nil
                Config.save(config)
            }) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
        }
        .padding(7)
        .background(Color.gray.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
    }
}

class AddModelState: ObservableObject {
    @Published var modelId = ""
    @Published var inputPrice = 0.0
    @Published var outputPrice = 2.40
}

struct AddModelSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var engine: Engine
    @StateObject private var state = AddModelState()

    var body: some View {
        VStack(spacing: 14) {
            Text("Add Model Pricing")
                .font(.title3)
            VStack(alignment: .leading, spacing: 10) {
                TextField("Model ID (e.g., gpt-4o)", text: $state.modelId)
                    .textFieldStyle(.roundedBorder)
                HStack(spacing: 10) {
                    VStack(alignment: .leading) {
                        Text("Input price (per 1M)")
                            .font(.system(size: 11))
                        TextField("0.00", value: $state.inputPrice, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: .infinity)
                    }
                    VStack(alignment: .leading) {
                        Text("Output price (per 1M)")
                            .font(.system(size: 11))
                        TextField("0.00", value: $state.outputPrice, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(width: 300)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.bordered)
                Button("Add") {
                    guard !state.modelId.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                    var config = engine.scanner.config
                    config.pricing[state.modelId] = Pricing(inputPerM: state.inputPrice, outputPerM: state.outputPrice)
                    Config.save(config)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.modelId.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding()
        .frame(width: 340)
    }
}

class EditModelState: ObservableObject {
    var modelId: String
    var inputPrice: Double
    var outputPrice: Double
    
    init(modelId: String, inputPrice: Double, outputPrice: Double) {
        self.modelId = modelId
        self.inputPrice = inputPrice
        self.outputPrice = outputPrice
    }
}

struct EditModelSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var engine: Engine
    @ObservedObject var state: EditModelState

    init(engine: Engine, modelId: String, inputPrice: Double, outputPrice: Double) {
        self.engine = engine
        self.state = EditModelState(modelId: modelId, inputPrice: inputPrice, outputPrice: outputPrice)
    }

    var body: some View {
        VStack(spacing: 14) {
            Text("Edit Model Pricing")
                .font(.title3)
            VStack(alignment: .leading, spacing: 10) {
                TextField("Model ID", text: $state.modelId)
                    .textFieldStyle(.roundedBorder)
                HStack(spacing: 10) {
                    VStack(alignment: .leading) {
                        Text("Input price (per 1M)")
                            .font(.system(size: 11))
                        TextField("0.00", value: $state.inputPrice, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: .infinity)
                    }
                    VStack(alignment: .leading) {
                        Text("Output price (per 1M)")
                            .font(.system(size: 11))
                        TextField("0.00", value: $state.outputPrice, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(width: 300)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.bordered)
                Button("Save") {
                    guard !state.modelId.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                    var config = engine.scanner.config
                    config.pricing[state.modelId] = Pricing(inputPerM: state.inputPrice, outputPerM: state.outputPrice)
                    Config.save(config)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.modelId.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding()
        .frame(width: 340)
    }
}


// MARK: - Update Controller
//
// Plain ObservableObject (no @State — the SwiftUIMacros plugin is unavailable
// in this swiftc build; @StateObject + ObservableObject is the established
// pattern in this project).

final class UpdateController: ObservableObject {
    enum State {
        case idle
        case checking
        case latest
        case available(String)
        case downloading
        case error(String)
    }

    @Published var state: State = .idle

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
    }

    private let versionURL = URL(string: "https://raw.githubusercontent.com/annindyadas/bionic-token-monitor/main/version.json")!
    private func downloadURL(for version: String) -> URL? {
        URL(string: "https://github.com/annindyadas/bionic-token-monitor/releases/latest/download/Bionic-Token-Monitor-\(version).zip")
    }

    func checkForUpdates() {
        state = .checking
        URLSession.shared.dataTask(with: versionURL) { [weak self] data, _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.state = .error(error.localizedDescription)
                    return
                }
                guard let data,
                      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let remote = json["version"] as? String,
                      remote.range(of: #"^\d+(\.\d+)*$"#, options: .regularExpression) != nil else {
                    self.state = .error("Unable to fetch the latest version")
                    return
                }
                if self.compareVersions(self.currentVersion, remote) < 0 {
                    self.state = .available(remote)
                } else {
                    self.state = .latest
                }
            }
        }.resume()
    }

    func downloadAndInstall() {
        guard case let .available(version) = state,
              let downloadURL = downloadURL(for: version) else {
            state = .error("No valid update is available")
            return
        }
        state = .downloading
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("BionicTokenMonitor-Update-" + UUID().uuidString)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        URLSession.shared.downloadTask(with: downloadURL) { [weak self] tempURL, _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.state = .error(error.localizedDescription)
                    try? fm.removeItem(at: tempDir)
                    return
                }
                guard let tempURL else {
                    self.state = .error("Download failed")
                    try? fm.removeItem(at: tempDir)
                    return
                }
                do {
                    let zipPath = tempDir.appendingPathComponent("update.zip")
                    try fm.moveItem(at: tempURL, to: zipPath)

                    let task = Process()
                    task.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                    task.arguments = ["-x", "-k", zipPath.path, tempDir.path]
                    try task.run()
                    task.waitUntilExit()
                    guard task.terminationStatus == 0 else {
                        self.state = .error("Failed to extract the update archive")
                        try? fm.removeItem(at: tempDir)
                        return
                    }

                    let items = try fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
                    guard let appURL = items.first(where: { $0.pathExtension == "app" }) else {
                        self.state = .error("Could not find the .app bundle in the download")
                        try? fm.removeItem(at: tempDir)
                        return
                    }

                    // Install under the product's display name, including for
                    // users upgrading from the old BionicTokenMonitor.app name.
                    let current = URL(fileURLWithPath: Bundle.main.bundlePath)
                    let target = current.deletingLastPathComponent()
                        .appendingPathComponent("Bionic Token Monitor.app")
                    if target.path != current.path && fm.fileExists(atPath: target.path) {
                        self.state = .error("Bionic Token Monitor.app already exists beside this app")
                        try? fm.removeItem(at: tempDir)
                        return
                    }

                    // Move the old bundle aside first so a failed install can
                    // restore it; then remove the backup after the new bundle
                    // is in place.
                    let backup = current.deletingLastPathComponent()
                        .appendingPathComponent(".BionicTokenMonitor-Update-" + UUID().uuidString + ".app")
                    try fm.moveItem(at: current, to: backup)
                    do {
                        try fm.moveItem(at: appURL, to: target)
                    } catch {
                        try? fm.moveItem(at: backup, to: current)
                        throw error
                    }
                    try? fm.removeItem(at: backup)

                    let relauncher = Process()
                    relauncher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    relauncher.arguments = ["-n", target.path]
                    try relauncher.run()
                    NSApplication.shared.terminate(nil)
                } catch {
                    self.state = .error(error.localizedDescription)
                    try? fm.removeItem(at: tempDir)
                }
            }
        }.resume()
    }

    /// Returns < 0 if a < b, 0 if equal, > 0 if a > b.
    private func compareVersions(_ a: String, _ b: String) -> Int {
        let pa = a.split(separator: ".").compactMap { Int($0) }
        let pb = b.split(separator: ".").compactMap { Int($0) }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va < vb ? -1 : 1 }
        }
        return 0
    }
}

// MARK: - About View

struct AboutView: View {
    @ObservedObject var engine: Engine
    @StateObject private var updates = UpdateController()

    var body: some View {
        VStack(spacing: 0) {
            // Keep the About content centered while the update action stays at the bottom.
            Spacer()

            VStack(spacing: 8) {
                Image(systemName: "gauge.with.needle")
                    .font(.system(size: 40))
                    .foregroundStyle(.blue)

                Text("Bionic Token Monitor")
                    .font(.title2)
                    .fontWeight(.bold)

                Text("Version " + updates.currentVersion)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Divider()

                VStack(spacing: 4) {
                    Text("Created by")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text("Annindya Das")
                        .font(.title3)
                        .fontWeight(.semibold)
                    Text("© 2026")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }

                Divider()

                Text("A macOS menu bar widget for tracking LLM token metrics from your Bionic AI harness. Monitor token usage, speed, costs, and model performance in real-time.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)

                VStack(spacing: 2) {
                    Text("Built with SwiftUI")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Text("macOS 13+ · Apple Silicon")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(16)

            Spacer()

            // Bottom — update check
            updateSection
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var updateSection: some View {
        switch updates.state {
        case .idle:
            Button("Check for Updates") {
                updates.checkForUpdates()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)

        case .checking:
            ProgressView("Checking…")

        case .latest:
            Text("You're on the latest version")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

        case .available(let version):
            VStack(spacing: 8) {
                Text("Update available")
                    .font(.headline)
                Text("Version \(version) is ready. Click Update to download and install.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 8) {
                    Button("Update") { updates.downloadAndInstall() }
                        .buttonStyle(.borderedProminent)
                    Button("Cancel") { updates.state = .idle }
                        .buttonStyle(.bordered)
                }
            }

        case .downloading:
            ProgressView("Downloading update…")

        case .error(let msg):
            VStack(spacing: 8) {
                Text("Update check failed")
                    .font(.headline)
                    .foregroundStyle(.red)
                Text(msg)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Try Again") { updates.state = .idle }
                    .buttonStyle(.bordered)
            }
        }
    }
}

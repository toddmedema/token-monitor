import Foundation

// MARK: - Persisted state

struct EntryMeta: Codable {
    var model: String
    var tokens: Int
    var reasoningTokens: Int
    var exact: Bool
    var ts: Int64
    var gapSec: Double   // < 0 => unknown
    var tools: [String]
}

/// state.json — per-entry cache + scan frontiers. Aggregates are always DERIVED from
/// `entries`, never mutated incrementally, so re-walks / forks / shared chains cannot
/// double-count (BUILD-PROMPT 3.1).
struct JournalState: Codable {
    var frontiers: [String: String] = [:]   // "<project>/<sessionId>" -> processed head id
    var lastTs: [String: Int64] = [:]       // "<project>/<sessionId>" -> last ts seen in walk
    var entries: [String: EntryMeta] = [:]  // entryId -> assistant entry meta
    var contextTokens: [String: Int] = [:]  // entryId -> full context token count (all roles)

    init() {}

    init(frontiers: [String: String], lastTs: [String: Int64],
         entries: [String: EntryMeta], contextTokens: [String: Int]) {
        self.frontiers = frontiers
        self.lastTs = lastTs
        self.entries = entries
        self.contextTokens = contextTokens
    }

    // `contextTokens` was added after the first release: old state.json files lack the
    // key, and synthesized decoding would reject them (Swift does not apply property
    // defaults to missing keys) — which would force a full rescan on upgrade.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        frontiers = try c.decodeIfPresent([String: String].self, forKey: .frontiers) ?? [:]
        lastTs = try c.decodeIfPresent([String: Int64].self, forKey: .lastTs) ?? [:]
        entries = try c.decodeIfPresent([String: EntryMeta].self, forKey: .entries) ?? [:]
        contextTokens = try c.decodeIfPresent([String: Int].self, forKey: .contextTokens) ?? [:]
    }
}

// MARK: - Live status

enum LivePhase: String {
    case generating, toolRunning, idle
    var label: String {
        switch self {
        case .generating: return "Generating"
        case .toolRunning: return "Tool running"
        case .idle: return "Idle"
        }
    }
}

// MARK: - Derived stats

struct ModelStats {
    var calls = 0
    var tokens = 0
    var reasoningTokens = 0
    var genSec = 0.0
    var estTokens = 0
    var firstTs = Int64.max
    var lastTs = Int64.min
    var lastCallTps = 0.0
    var tools: [String: Int] = [:]
}

struct RecentCall: Identifiable {
    var uid = 0
    let ts: Int64
    let model: String
    let tokens: Int
    let gap: Double
    let tps: Double
    var id: Int { uid }
}

struct Stats {
    var byModel: [String: ModelStats] = [:]
    var totalCalls = 0
    var totalTokens = 0
    var totalGenSec = 0.0
    var estTokens = 0
    var tokensToday = 0
    var callsToday = 0
    var genSecToday = 0.0
    var peakTpsToday = 0.0
    var modelTokensToday: [String: Int] = [:]
    var daily: [(day: Date, tokens: Int)] = []   // last 14 local days, oldest first
    var recent: [RecentCall] = []
    var latestCall: RecentCall?
    var valueUSD = 0.0
    var firstUsed = Int64.min
    var lastUsed = Int64.max
    /// Tokens in the active session's full conversation (all roles, incl. tool I/O),
    /// i.e. what the next call will send as context. nil = no active session.
    var contextUsed: Int?
    var hasData: Bool { totalCalls > 0 }
}

struct ScanResult {
    var stats: Stats
    var phase: LivePhase
    var error: String?
    var changed: Bool
    var hasProject: Bool
    /// Generation windows of recently finished calls, for combined speed.
    var spans: [ServerLog.Span] = []
}

// MARK: - Scanner (core, no UI)

/// One pass: incremental journal scan + tokenization + aggregation + FSM.
/// Used by the app (Engine) and by the `--dump` CLI.
final class Scanner {
    /// state.json costs in proportion to the whole history to rewrite, so the
    /// app writes it at most this often, and once more on quit.
    static var saveInterval: TimeInterval = 10

    var config: Config
    private(set) var state: JournalState
    private(set) var fatalErrorMsg: String?
    private var tokenCache: [String: (bpe: BPE, exact: Bool)] = [:]
    /// Tokenizer files found at launch. Each takes tens of MB once loaded, so
    /// that waits until a model needs it.
    private var available: [(folder: String, path: String)] = []
    private var tokenizers: [String: BPE?] = [:]
    private var unsaved = false
    private var lastSave = -TimeInterval.infinity

    /// Open journals by database path.
    private var journals: [String: JournalCache] = [:]

    // Results kept while their inputs are unchanged, which is most ticks.
    private struct SpanKey: Equatable {
        var revision: Int
        var since: Int64
        var maxGap: Double
        var maxTps: Double
    }
    private var spanMemo: [String: (key: SpanKey, spans: [ServerLog.Span])] = [:]
    private var contextMemo: (revision: Int, session: String, head: String, model: String?, tokens: Int)?
    /// Bumped whenever `state.entries` changes.
    private var entriesRevision = 0
    private var statsMemo: (revision: Int, today: Date, config: Config, stats: Stats)?
    private var timesMemo: (revision: Int, sorted: [Int64])?

    init(config: Config) {
        self.config = config
        self.state = Scanner.loadState()
        self.loadTokenizers()
    }

    // MARK: state persistence

    static func loadState() -> JournalState {
        let url = URL(fileURLWithPath: Paths.stateFile)
        if let d = try? Data(contentsOf: url),
           let s = try? JSONDecoder().decode(JournalState.self, from: d) {
            return s
        }
        return JournalState()
    }

    func save() {
        try? FileManager.default.createDirectory(
            atPath: Paths.appSupport, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(state) {
            try? d.write(to: URL(fileURLWithPath: Paths.stateFile), options: .atomic)
        }
        unsaved = false
        lastSave = ProcessInfo.processInfo.systemUptime
    }

    /// `save`, unless one happened within `saveInterval`; the change is then
    /// written by a later call.
    func saveIfDue(changed: Bool) {
        unsaved = unsaved || changed
        if unsaved, ProcessInfo.processInfo.systemUptime - lastSave >= Scanner.saveInterval { save() }
    }

    func saveIfUnsaved() {
        if unsaved { save() }
    }

    func clearState() {
        try? FileManager.default.removeItem(atPath: Paths.stateFile)
        state = JournalState()
        entriesRevision += 1
        // Read the journals from scratch as well.
        journals = [:]
        spanMemo = [:]
        contextMemo = nil
        unsaved = false
        lastSave = -.infinity
    }

    // MARK: tokenizers

    private func loadTokenizers() {
        let root = config.resolvedModelsRoot
        guard let pubs = try? FileManager.default.contentsOfDirectory(atPath: root) else { return }
        for pub in pubs.sorted() {
            let pubPath = root + "/" + pub
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: pubPath) else {
                continue
            }
            for name in names.sorted() {
                let tj = pubPath + "/" + name + "/tokenizer.json"
                guard FileManager.default.fileExists(atPath: tj) else { continue }
                available.append((name, tj))
            }
        }
        available.sort { $0.folder < $1.folder }
    }

    /// nil when the file isn't a tokenizer this app can reproduce exactly.
    private func tokenizer(_ path: String) -> BPE? {
        if let t = tokenizers[path] { return t }
        let t = autoreleasepool { BPE(path) }
        // Parsing the file builds tens of MB of Foundation objects that are freed
        // again but would stay resident, since malloc keeps freed pages.
        malloc_zone_pressure_relief(nil, 0)
        tokenizers.updateValue(t, forKey: path)
        return t
    }

    static func norm(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "." }
    }

    /// Model id -> its own tokenizer, or nil (caller falls back). Matching is done on the
    /// model-name part WITHOUT the publisher prefix (BUILD-PROMPT 3.3, verified).
    private func bpe(for model: String) -> (bpe: BPE, exact: Bool)? {
        if let c = tokenCache[model] { return c }
        let namePart = model.split(separator: "/").last.map { String($0) } ?? model
        let n = Scanner.norm(namePart)
        var result: (bpe: BPE, exact: Bool)?
        if !n.isEmpty {
            for a in available where Scanner.norm(a.folder).contains(n) {
                guard let b = tokenizer(a.path) else { continue }
                result = (b, true)
                break
            }
        }
        tokenCache[model] = result
        return result
    }

    private func fallbackBPE() -> (bpe: BPE, exact: Bool)? {
        let sorted = available.sorted {
            let lq = $0.folder.lowercased().contains("qwen") ? 0 : 1
            let rq = $1.folder.lowercased().contains("qwen") ? 0 : 1
            return lq == rq ? $0.folder < $1.folder : lq < rq
        }
        for a in sorted {
            if let b = tokenizer(a.path) { return (b, false) }
        }
        return nil
    }

    private func countText(_ s: String, model: String?) -> (n: Int, exact: Bool) {
        guard !s.isEmpty else { return (0, true) }
        if let m = model, let (b, ex) = bpe(for: m) { return (b.count(s), ex) }
        if let (b, ex) = fallbackBPE() { return (b.count(s), ex) }
        return (Int((Double(s.count) / 3.5).rounded()), false)   // last-resort heuristic
    }

    /// Per assistant entry: sum over parts (BUILD-PROMPT 3.3 step 5).
    private func tokenize(_ parts: [[String: Any]], model: String?) -> (tokens: Int, reasoning: Int, exact: Bool) {
        var total = 0
        var reasoning = 0
        var exact = true
        for p in parts {
            let t = p["type"] as? String
            if t == "text" || t == "reasoning" {
                let txt = (p["text"] as? String) ?? ""
                let (n, ex) = countText(txt, model: model)
                total += n
                if t == "reasoning" { reasoning += n }
                exact = exact && ex
            } else if t == "toolCallRequest" {
                // name + compact JSON (sorted keys) — matches the python reference baseline
                let name = (p["name"] as? String) ?? ""
                let (n, ex) = countText(name + compactJSON(p["parameters"]), model: model)
                total += n
                exact = exact && ex
            }
        }
        return (total, reasoning, exact)
    }

    /// Full context token count for one message entry (all roles, all parts that reach
    /// the model): user text, assistant text/reasoning/toolCallRequest, tool results.
    /// Assistant entries reuse the cached `entries` value (identical part set).
    /// Results are cached in `state.contextTokens` — BPE is O(n²) per piece, so
    /// re-counting a 460-entry chain every 1.5 s tick is not an option.
    private func contextTokens(for e: EntryRecord, id: EntryID, model: String?,
                               in journal: JournalCache) throws -> Int {
        let key = journal.string(id)
        if let c = state.contextTokens[key] { return c }
        // Same part set as the usage counter — reuse the cache when present.
        if e.role == .assistant, let n = state.entries[key]?.tokens {
            state.contextTokens[key] = n
            return n
        }
        guard let parts = try journal.parts(of: id) else { return 0 }
        if e.role == .assistant {
            let n = tokenize(parts, model: model).tokens
            state.contextTokens[key] = n
            return n
        }
        var total = 0
        for p in parts {
            let t = p["type"] as? String
            if t == "text" {
                let (n, _) = countText((p["text"] as? String) ?? "", model: model)
                total += n
            } else if t == "toolCallRequest" {
                let name = (p["name"] as? String) ?? ""
                let (n, _) = countText(name + compactJSON(p["parameters"]), model: model)
                total += n
            } else if t == "toolCallResult" {
                for r in (p["result"] as? [[String: Any]]) ?? []
                where (r["type"] as? String) == "text" {
                    let (n, _) = countText((r["text"] as? String) ?? "", model: model)
                    total += n
                }
            } else if t == "image" {
                total += 1000   // rough vision-token estimate; images are rare in journals
            }
        }
        state.contextTokens[key] = total
        return total
    }

    private func compactJSON(_ obj: Any?) -> String {
        guard let obj, JSONSerialization.isValidJSONObject(obj),
              let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else {
            return "{}"
        }
        return s
    }

    // MARK: scan

    func scan() -> ScanResult {
        // Parsing leaves autoreleased objects behind; free them every time.
        let result = autoreleasepool { scanJournals() }
        // Reading a whole journal leaves tens of MB freed but still resident.
        // That happens at launch or after a rewrite, never on an ordinary tick.
        var fullRead = false
        for journal in journals.values where journal.takeFullRead() { fullRead = true }
        if fullRead { malloc_zone_pressure_relief(nil, 0) }
        return result
    }

    private func scanJournals() -> ScanResult {
        fatalErrorMsg = nil
        let fm = FileManager.default
        let bionic = config.resolvedBionicRoot
        var changed = false
        var hasProject = false
        // NOTE: must not be NaN — any score > NaN is false, which would skip the first session.
        var bestScore = -Double.infinity
        var fsmSession: SessionInfo?
        var fsmJournal: JournalCache?
        var present: [String: JournalCache] = [:]
        // Read snapshots stay open until the context count is done.
        defer { present.values.forEach { $0.release() } }
        var spans: [ServerLog.Span] = []
        var anyGenerating = false
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let activeSince = now - 10 * 60 * 1000
        // Back to yesterday, so the latest speed survives midnight.
        let spansSince = Int64(Calendar.current.startOfDay(for: Date())
            .addingTimeInterval(-86400).timeIntervalSince1970 * 1000)

        guard let items = try? fm.contentsOfDirectory(atPath: bionic + "/projects") else {
            journals = [:]
            spanMemo = [:]
            return ScanResult(stats: deriveStats(contextUsed: nil), phase: .idle, error: nil,
                              changed: false, hasProject: false)
        }

        for name in items.sorted() {
            let db = bionic + "/projects/" + name + "/.internal/ng-sessions.sqlite"
            guard fm.fileExists(atPath: db) else { continue }
            let journal = journals[db] ?? JournalCache(path: db)
            present[db] = journal
            guard journal.connect() else { continue }
            hasProject = true
            do {
                try journal.refresh()
                let sessions = journal.sessions
                spans += journalSpans(journal, since: spansSince)
                // With several sessions in parallel, the one the status FSM
                // follows is often idle while others wait on their model.
                // Go by the message's own time: `updated_timestamp` can stay
                // hours old on a session that is still working.
                anyGenerating = anyGenerating || sessions.contains { s in
                    guard let e = journal.lastMessage(from: journal.id(s.head)),
                          e.role == .user || e.role == .tool else { return false }
                    return (e.ts ?? 0) >= activeSince
                }

                var primary = sessions.filter { ($0.parent ?? "").isEmpty }
                primary.sort { $0.updated > $1.updated }
                var subs = sessions.filter { !($0.parent ?? "").isEmpty }
                subs.sort { $0.updated > $1.updated }
                let ordered = primary + (config.includeSubSessions ? subs : [])

                for s in ordered {
                    // FSM candidate (globally latest session, preferring primaries)
                    let score = Double(s.updated) + ((s.parent ?? "").isEmpty ? 1e15 : 0)
                    if score > bestScore {
                        bestScore = score
                        fsmSession = s
                        fsmJournal = journal
                    }

                    let key = name + "/" + s.id
                    guard let head = s.head, !head.isEmpty, state.frontiers[key] != head else {
                        continue
                    }
                    let chain = try journal.checkedWalk(
                        head: journal.id(head), frontier: state.frontiers[key].map { journal.id($0) })
                    var lastTs = state.lastTs[key]
                    for entryID in chain.reversed() {   // chronological
                        guard let e = journal.record(entryID) else { continue }
                        let prevTs = lastTs
                        if let ts = e.ts { lastTs = ts }
                        let id = journal.string(entryID)
                        guard e.kind == .message, e.role == .assistant,
                              state.entries[id] == nil, let ts = e.ts,
                              let parts = try journal.parts(of: entryID) else { continue }
                        let (tokens, reasoning, exact) = tokenize(parts, model: s.model)
                        var gapSec = -1.0
                        if let pt = prevTs { gapSec = Double(ts - pt) / 1000.0 }
                        var tools: [String] = []
                        for p in parts where (p["type"] as? String) == "toolCallRequest" {
                            if let n = p["name"] as? String { tools.append(n) }
                        }
                        state.entries[id] = EntryMeta(
                            model: s.model ?? "unknown",
                            tokens: tokens,
                            reasoningTokens: reasoning,
                            exact: exact,
                            ts: ts,
                            gapSec: gapSec,
                            tools: tools)
                        entriesRevision += 1
                        changed = true
                    }
                    state.frontiers[key] = head
                    if let lt = lastTs { state.lastTs[key] = lt }
                }

                // Prune sessions that no longer exist.
                let ids = Set(sessions.map { $0.id })
                for k in Array(state.frontiers.keys) where k.hasPrefix(name + "/") {
                    let sid = String(k.dropFirst(name.count + 1))
                    if !ids.contains(sid) {
                        state.frontiers[k] = nil
                        state.lastTs[k] = nil
                        changed = true
                    }
                }
            } catch let err as JournalError {
                fatalErrorMsg = "\(name): \(err.description)"
            } catch {
                fatalErrorMsg = "\(name): \(error)"
            }
        }

        journals = present
        spanMemo = spanMemo.filter { present[$0.key] != nil }

        // Live-status FSM (BUILD-PROMPT 3.2)
        var phase = LivePhase.idle
        if let s = fsmSession, let journal = fsmJournal,
           let e = journal.lastMessage(from: journal.id(s.head)) {
            switch e.role {
            case .assistant:
                phase = e.hasToolCall ? .toolRunning : .idle
            case .user, .tool:
                phase = .generating
            default:
                phase = .idle
            }
            if let ts = e.ts, now - ts > 10 * 60 * 1000 { phase = .idle }
        }
        if anyGenerating { phase = .generating }

        // Live context usage: full token count of the active session's conversation.
        var contextUsed: Int?
        if let s = fsmSession, let journal = fsmJournal, let head = s.head, !head.isEmpty {
            if let m = contextMemo, m.revision == journal.revision, m.session == s.id,
               m.head == head, m.model == s.model {
                contextUsed = m.tokens
            } else {
                let cacheCountBefore = state.contextTokens.count
                do {
                    var total = 0
                    for id in journal.walk(head: journal.id(head), frontier: nil) {
                        guard let e = journal.record(id), e.kind == .message else { continue }
                        total += try contextTokens(for: e, id: id, model: s.model, in: journal)
                    }
                    contextUsed = total
                    contextMemo = (journal.revision, s.id, head, s.model, total)
                } catch {
                    fatalErrorMsg = "context: \(error)"
                }
                // Persist the cache even when no new assistant entry arrived, so
                // an idle session isn't re-tokenized after a restart.
                if state.contextTokens.count > cacheCountBefore { changed = true }
            }
        }

        return ScanResult(stats: deriveStats(contextUsed: contextUsed), phase: phase,
                          error: fatalErrorMsg, changed: changed, hasProject: hasProject,
                          spans: spans)
    }

    /// One generation window per model reply finished since `since`: from the
    /// message before it to the reply. Covers every session, including
    /// sub-sessions left out of usage totals, because they load the machine
    /// all the same. Reads all entries rather than walking session chains:
    /// rewritten history drops finished replies from their chain.
    private func journalSpans(_ journal: JournalCache, since: Int64) -> [ServerLog.Span] {
        let key = SpanKey(revision: journal.revision, since: since,
                          maxGap: config.maxGapSecondsForSpeed, maxTps: config.maxPlausibleTps)
        if let m = spanMemo[journal.path], m.key == key { return m.spans }
        let spans: [ServerLog.Span] = journal.replyIDs.compactMap { id in
            guard let e = journal.record(id), let tokens = e.generatedTokens, tokens > 0,
                  let ts = e.ts, ts >= since,
                  let startTs = journal.lastMessage(from: e.prev)?.ts,
                  let seconds = speedGap(tokens: tokens, gapSec: Double(ts - startTs) / 1000)
            else { return nil }
            return ServerLog.Span(end: Date(timeIntervalSince1970: Double(ts) / 1000),
                                  seconds: seconds, tokens: tokens)
        }
        spanMemo[journal.path] = (key, spans)
        return spans
    }

    // MARK: aggregation

    /// Generation seconds usable for speed math, or nil when unreliable.
    /// Journal entries written in a batch (session replay / flush / sub-agent
    /// sync) carry millisecond spacing while holding full generations — a
    /// 15K-token message 1 ms after its predecessor is not a 15M t/s run.
    /// Floor: 1 s, or tokens/ceiling s where the ceiling is the user-set
    /// `maxPlausibleTps` (default 1000).
    private func speedGap(_ m: EntryMeta) -> Double? {
        speedGap(tokens: m.tokens, gapSec: m.gapSec)
    }

    private func speedGap(tokens: Int, gapSec: Double) -> Double? {
        guard gapSec > 0, gapSec <= config.maxGapSecondsForSpeed else { return nil }
        let ceiling = config.maxPlausibleTps > 0 ? config.maxPlausibleTps : 1000.0
        let floor = max(1.0, Double(tokens) / ceiling)
        return gapSec >= floor ? gapSec : nil
    }

    func deriveStats(contextUsed: Int? = nil) -> Stats {
        let todayStart = Calendar.current.startOfDay(for: Date())
        var s: Stats
        if let m = statsMemo, m.revision == entriesRevision, m.today == todayStart,
           m.config == config {
            s = m.stats
        } else {
            s = aggregate(todayStart: todayStart)
            statsMemo = (entriesRevision, todayStart, config, s)
        }
        s.contextUsed = contextUsed
        return s
    }

    private func aggregate(todayStart: Date) -> Stats {
        var byModel: [String: ModelStats] = [:]
        var totalCalls = 0
        var totalTokens = 0
        var estTokens = 0
        var totalGenSec = 0.0
        var firstUsed = Int64.max
        var lastUsed = Int64.min
        var recent: [RecentCall] = []
        var dayBuckets: [Int64: Int] = [:]

        var tokensToday = 0
        var callsToday = 0
        var genSecToday = 0.0
        var peakTpsToday = 0.0
        var modelTokensToday: [String: Int] = [:]

        // Calendar arithmetic is slow, so each recent day is worked out once.
        let cal = Calendar.current
        let oldestDay = todayStart.addingTimeInterval(-14 * 86400)
        var days: [DateInterval] = []
        func dayStart(of d: Date) -> Date? {
            if let known = days.first(where: { $0.start <= d && d < $0.end }) { return known.start }
            guard let day = cal.dateInterval(of: .day, for: d) else { return nil }
            days.append(day)
            return day.start
        }

        for (_, m) in state.entries {
            totalCalls += 1
            totalTokens += m.tokens
            estTokens += m.exact ? 0 : m.tokens
            if m.ts < firstUsed { firstUsed = m.ts }
            if m.ts > lastUsed { lastUsed = m.ts }
            if let g = speedGap(m) { totalGenSec += g }

            // Taken out while edited, so its tool counts aren't copied each time.
            var ms = byModel.removeValue(forKey: m.model) ?? ModelStats()
            ms.calls += 1
            ms.tokens += m.tokens
            ms.reasoningTokens += m.reasoningTokens
            if !m.exact { ms.estTokens += m.tokens }
            if let g = speedGap(m) { ms.genSec += g }
            if m.ts < ms.firstTs { ms.firstTs = m.ts }
            if m.ts > ms.lastTs {
                ms.lastTs = m.ts
                ms.lastCallTps = speedGap(m).map { Double(m.tokens) / $0 } ?? 0
            }
            for t in m.tools { ms.tools[t, default: 0] += 1 }
            byModel[m.model] = ms

            // A day never starts after a moment in it: older entries need no lookup.
            let d = Date(timeIntervalSince1970: Double(m.ts) / 1000)
            if d >= oldestDay, let day = dayStart(of: d), day >= oldestDay {
                let key = Int64(day.timeIntervalSince1970)
                dayBuckets[key] = (dayBuckets[key] ?? 0) + m.tokens
                if day == todayStart {
                    tokensToday += m.tokens
                    callsToday += 1
                    modelTokensToday[m.model, default: 0] += m.tokens
                    if let g = speedGap(m) {
                        genSecToday += g
                        let tps = Double(m.tokens) / g
                        if tps > peakTpsToday { peakTpsToday = tps }
                    }
                }
            }

            recent.append(RecentCall(
                ts: m.ts, model: m.model, tokens: m.tokens,
                gap: m.gapSec, tps: speedGap(m).map { Double(m.tokens) / $0 } ?? 0))
        }

        recent.sort { $0.ts > $1.ts }
        for (i, _) in recent.prefix(50).enumerated() { recent[i].uid = i }
        recent = Array(recent.prefix(50))

        var daily: [(day: Date, tokens: Int)] = []
        for i in (0..<14).reversed() {
            let day = todayStart.addingTimeInterval(Double(-i * 86400))
            daily.append((day, dayBuckets[Int64(day.timeIntervalSince1970)] ?? 0))
        }

        var valueUSD = 0.0
        for (model, ms) in byModel {
            valueUSD += Double(ms.tokens) / 1_000_000 * config.outputPerM(model)
        }

        var s = Stats()
        s.byModel = byModel
        s.totalCalls = totalCalls
        s.totalTokens = totalTokens
        s.totalGenSec = totalGenSec
        s.estTokens = estTokens
        s.tokensToday = tokensToday
        s.callsToday = callsToday
        s.genSecToday = genSecToday
        s.peakTpsToday = peakTpsToday
        s.modelTokensToday = modelTokensToday
        s.daily = daily
        s.recent = recent
        s.latestCall = recent.first
        s.valueUSD = valueUSD
        s.firstUsed = firstUsed
        s.lastUsed = lastUsed
        return s
    }

    /// Fold API-only completions (e.g. VS Code Copilot via the LM Studio base
    /// URL) into journal-derived stats. Those calls never write journal
    /// entries, so without this the stats miss them entirely.
    ///
    /// Dedup: a completion is skipped when a journal entry exists within
    /// `dedupWindowSec` of it — measured on real data, journal entries for
    /// the same call land within ±4.6 s, while the nearest entry for a
    /// missed call is ≥81 s away, so 10 s cleanly separates the two.
    func mergeApiCompletions(_ s: Stats, completions: [ServerLog.Completion],
                             dedupWindowSec: Double = 10) -> Stats {
        var s = s
        guard !completions.isEmpty else { return s }

        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date())
        let journalTs = sortedEntryTimes()
        var pricedJournalCalls = Set<Int>()
        let windowMs = Int64(dedupWindowSec * 1000)

        for c in completions {
            let ts = Int64(c.ts.timeIntervalSince1970 * 1000)
            // Already counted by the journal? Each journal entry stands for at most
            // one completion: the first unclaimed one within the window, by binary search.
            var lo = 0
            var hi = journalTs.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if journalTs[mid] < ts - windowMs { lo = mid + 1 } else { hi = mid }
            }
            var j = lo
            while j < journalTs.count, journalTs[j] <= ts + windowMs, pricedJournalCalls.contains(j) { j += 1 }
            if j < journalTs.count, journalTs[j] <= ts + windowMs {
                // Journal entries include generated tokens but not the prompt;
                // use the server log to add the missing input-token estimate.
                pricedJournalCalls.insert(j)
                s.valueUSD += Double(c.prompt) / 1_000_000 * config.inputPerM(c.model ?? "api")
                continue
            }

            let model = c.model ?? "api"
            let tps = c.tps > 0 ? c.tps : (c.seconds > 0 ? Double(c.tokens) / c.seconds : 0)

            s.totalCalls += 1
            s.totalTokens += c.tokens
            if ts < s.firstUsed { s.firstUsed = ts }
            if ts > s.lastUsed { s.lastUsed = ts }
            if c.seconds > 0 { s.totalGenSec += c.seconds }

            var ms = s.byModel[model] ?? ModelStats()
            ms.calls += 1
            ms.tokens += c.tokens
            if c.seconds > 0 { ms.genSec += c.seconds }
            if ts < ms.firstTs { ms.firstTs = ts }
            if ts > ms.lastTs {
                ms.lastTs = ts
                ms.lastCallTps = tps
            }
            s.byModel[model] = ms

            if let dayStart = cal.dateInterval(of: .day, for: c.ts)?.start,
               dayStart >= todayStart.addingTimeInterval(-14 * 86400) {
                let key = Int64(dayStart.timeIntervalSince1970)
                if let i = s.daily.firstIndex(where: { Int64($0.day.timeIntervalSince1970) == key }) {
                    s.daily[i].tokens += c.tokens
                }
                if dayStart == todayStart {
                    s.tokensToday += c.tokens
                    s.callsToday += 1
                    s.modelTokensToday[model, default: 0] += c.tokens
                    if c.seconds > 0 {
                        s.genSecToday += c.seconds
                        if tps > s.peakTpsToday { s.peakTpsToday = tps }
                    }
                }
            }

            s.recent.append(RecentCall(ts: ts, model: model, tokens: c.tokens,
                                       gap: -1, tps: tps))
            s.valueUSD += Double(c.prompt) / 1_000_000 * config.inputPerM(model)
                + Double(c.tokens) / 1_000_000 * config.outputPerM(model)
        }

        s.recent.sort { $0.ts > $1.ts }
        for (i, _) in s.recent.prefix(50).enumerated() { s.recent[i].uid = i }
        s.recent = Array(s.recent.prefix(50))
        s.latestCall = s.recent.first
        return s
    }

    private func sortedEntryTimes() -> [Int64] {
        if let m = timesMemo, m.revision == entriesRevision { return m.sorted }
        let sorted = state.entries.values.map { $0.ts }.sorted()
        timesMemo = (entriesRevision, sorted)
        return sorted
    }
}

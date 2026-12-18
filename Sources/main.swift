import Foundation

let args = Array(CommandLine.arguments.dropFirst())

// MARK: - CLI helpers

func resolveDefaultTokenizer() -> String? {
    let config = Config.load()
    let root = config.resolvedModelsRoot
    guard let pubs = try? FileManager.default.contentsOfDirectory(atPath: root) else { return nil }
    var found: [String] = []
    for pub in pubs {
        let pp = root + "/" + pub
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: pp) else { continue }
        for n in names {
            found.append(pp + "/" + n + "/tokenizer.json")
        }
    }
    return found
        .filter { FileManager.default.fileExists(atPath: $0) }
        .sorted()
        .first
}

/// `--selftest <corpus.jsonl> [tokenizer.json]` — print "<index> <count>" per line.
func selftest(_ corpusPath: String, _ tokenizerArg: String?) -> Int32 {
    let tokPath = tokenizerArg ?? resolveDefaultTokenizer()
    guard let tokPath else {
        print("error: no tokenizer.json found (pass a path or set TOKEN_MONITOR_MODELS_ROOT)")
        return 1
    }
    guard let tok = BPE(tokPath) else {
        print("error: cannot load tokenizer at \(tokPath)")
        return 1
    }
    guard let content = try? String(contentsOfFile: corpusPath, encoding: .utf8) else {
        print("error: cannot read corpus at \(corpusPath)")
        return 1
    }
    let lines = content
        .components(separatedBy: .newlines)
        .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    for (i, line) in lines.enumerated() {
        var text = line
        if let d = line.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
           let t = obj["text"] as? String {
            text = t
        }
        print("\(i) \(tok.count(text))")
    }
    return 0
}

func rescan() -> Int32 {
    do {
        try FileManager.default.removeItem(atPath: Paths.stateFile)
        print("State cleared: \(Paths.stateFile)")
    } catch {
        print("No state to clear.")
    }
    print("Next launch will full-scan the journal.")
    return 0
}

/// `--dump` — one scan + derived stats as JSON (baseline validation).
func dump() -> Int32 {
    let config = Config.load()
    let scanner = Scanner(config: config)
    let r = scanner.scan()
    scanner.save()
    if let e = r.error {
        print("error: \(e)")
        return 1
    }
    // Merge API-only completions (server log) the same way the app does,
    // so --dump reflects what the UI shows.
    let serverLog = ServerLog(bionicRoot: config.resolvedBionicRoot)
    serverLog.poll()
    let activity = EngineActivity(bionicRoot: config.resolvedBionicRoot)
    _ = activity.sample()
    Thread.sleep(forTimeInterval: 1)
    let engineBusy = activity.sample()
    let merged = scanner.mergeApiCompletions(r.stats, completions: serverLog.completions)
    let spans = ServerLog.mergeSpans(log: serverLog.spans, journal: r.spans)

    func byModelJSON(_ s: Stats) -> [String: [String: Any]] {
        s.byModel.mapValues { m in
            [
                "calls": m.calls,
                "tokens": m.tokens,
                "genSec": m.genSec,
                "avgTps": m.genSec > 0 ? Double(m.tokens) / m.genSec : 0.0,
                "estTokens": m.estTokens,
            ]
        }
    }
    func statsJSON(_ s: Stats) -> [String: Any] {
        [
            "totalCalls": s.totalCalls,
            "totalTokens": s.totalTokens,
            "totalGenSec": s.totalGenSec,
            "avgTps": s.totalGenSec > 0 ? Double(s.totalTokens) / s.totalGenSec : 0.0,
            "tokensToday": s.tokensToday,
            "callsToday": s.callsToday,
            "genSecToday": s.genSecToday,
            "contextUsed": s.contextUsed ?? NSNull(),
            "estTokens": s.estTokens,
            "byModel": byModelJSON(s),
        ]
    }
    let out: [String: Any] = [
        "journalOnly": statsJSON(r.stats),
        "withApi": statsJSON(merged),
        "apiCompletionsSeen": serverLog.completions.count,
        "combinedTpsToday": ServerLog.combinedTpsToday(spans),
        "latestCombinedTps": ServerLog.latestCombined(spans)?.tps ?? 0,
        "phase": (serverLog.generating || engineBusy ? .generating : r.phase).rawValue,
        "journalPhase": r.phase.rawValue,
        "engineBusy": engineBusy,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: out,
                                                 options: [.prettyPrinted, .sortedKeys]),
          let s = String(data: data, encoding: .utf8) else {
        print("error: cannot serialize stats")
        return 1
    }
    print(s)
    return 0
}

func doctor() -> Int32 {
    var failures = 0
    func ok(_ s: String) { print("✓ " + s) }
    func warn(_ s: String) { print("⚠ " + s) }
    func fail(_ s: String) {
        failures += 1
        print("✗ " + s)
    }

    print("Bionic Token Monitor --doctor")
    let config = Config.load()
    print("config:  " + Paths.configFile)
    print("state:   " + Paths.stateFile + (FileManager.default.fileExists(atPath: Paths.stateFile)
        ? "" : " (absent — first launch full-scans)"))

    let bionic = config.resolvedBionicRoot
    print("bionic root: " + bionic)
    guard FileManager.default.fileExists(atPath: bionic) else {
        fail("bionic root not found")
        return 1
    }
    ok("bionic root found")

    let fm = FileManager.default
    guard let projNames = try? fm.contentsOfDirectory(atPath: bionic + "/projects") else {
        fail("no projects dir under bionic root")
        return 1
    }
    var totalSessions = 0
    var totalEntries = 0
    var spilledIDs = 0
    var mismatchedIDs = 0
    var knownModels = Set<String>()
    var layoutOK = true
    var projCount = 0
    for name in projNames.sorted() {
        let db = bionic + "/projects/" + name + "/.internal/ng-sessions.sqlite"
        guard fm.fileExists(atPath: db) else { continue }
        projCount += 1
        do {
            let reader = try JournalReader(dbPath: db)
            let sessions = try reader.sessions()
            let check = try reader.checkEntries()
            totalSessions += sessions.count
            totalEntries += check.entries
            spilledIDs += check.spilled
            mismatchedIDs += check.mismatched
            for s in sessions { if let m = s.model { knownModels.insert(m) } }
            print("  project \(name.prefix(8)): \(sessions.count) sessions, \(check.entries) entries")
        } catch {
            layoutOK = false
            fail("project \(name.prefix(8)): \(error)")
        }
    }
    guard projCount > 0 else {
        fail("no project with a journal found")
        return 1
    }
    ok("\(projCount) project(s) with journals: \(totalSessions) sessions, \(totalEntries) entries")
    guard layoutOK else {
        fail("journal layout changed — update Journal.swift")
        return 1
    }
    if mismatchedIDs > 0 {
        fail("\(mismatchedIDs) entry id(s) do not survive being packed into 128 bits")
        return 1
    }
    ok("entry ids pack into 128 bits and back unchanged (\(spilledIDs) kept as text; expected 0)")

    let apiStr = config.apiBase
    print("api:     " + apiStr + "/api/v0/models")
    let data = LiveAPI.fetchSync(apiStr + "/api/v0/models")
    if let data,
       let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
       let arr = root["data"] as? [[String: Any]] {
        ok("API reachable")
        for d in arr {
            guard let id = d["id"] as? String else { continue }
            let state = d["state"] as? String ?? "?"
            let ctx = (d["loaded_context_length"] as? NSNumber)?.intValue
            if state == "loaded" {
                print("  loaded: " + id + (ctx.map { ", ctx \($0)" } ?? ""))
            } else {
                print("  not loaded: " + id)
            }
            knownModels.insert(id)
        }
    } else {
        warn("API not reachable (Bionic offline?) — journal metrics still work")
    }

    let modelsRoot = config.resolvedModelsRoot
    var available: [(folder: String, bpe: BPE)] = []
    if let pubs = try? fm.contentsOfDirectory(atPath: modelsRoot) {
        for pub in pubs.sorted() {
            let pp = modelsRoot + "/" + pub
            guard let names = try? fm.contentsOfDirectory(atPath: pp) else { continue }
            for n in names.sorted() {
                let tj = pp + "/" + n + "/tokenizer.json"
                if fm.fileExists(atPath: tj), let bpe = BPE(tj) {
                    available.append((n, bpe))
                }
            }
        }
    }
    ok("\(available.count) tokenizer(s) found under \(modelsRoot)")
    for id in knownModels.sorted() {
        let namePart = id.split(separator: "/").last.map { String($0) } ?? id
        let n = Scanner.norm(namePart)
        var desc = "heuristic (no tokenizer match — chars/3.5)"
        for a in available where Scanner.norm(a.folder).contains(n) {
            desc = "exact (matches " + a.folder + "/tokenizer.json)"
            break
        }
        print("  model \(id): " + desc)
    }

    print(failures == 0 ? "OK" : "FAILED (\(failures) problem(s))")
    return failures == 0 ? 0 : 1
}

// MARK: - dispatch (no @main: top-level code + App.main() per BUILD-PROMPT section 5)

switch args.first {
case "--doctor":
    exit(doctor())
case "--selftest":
    guard args.count >= 2 else {
        print("usage: BionicTokenMonitor --selftest <corpus.jsonl> [tokenizer.json]")
        exit(2)
    }
    exit(selftest(args[1], args.count >= 3 ? args[2] : nil))
case "--rescan":
    exit(rescan())
case "--dump":
    exit(dump())
default:
    TokenMonitorApp.main()
}

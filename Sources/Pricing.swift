import Foundation

struct Pricing: Codable, Equatable {
    var inputPerM: Double
    var outputPerM: Double
    
    static func == (lhs: Pricing, rhs: Pricing) -> Bool {
        lhs.inputPerM == rhs.inputPerM && lhs.outputPerM == rhs.outputPerM
    }
}

enum Paths {
    /// `TOKEN_MONITOR_APP_SUPPORT` moves config and state elsewhere, so a test
    /// run can't touch the real ones (`HOME` doesn't: the home directory comes
    /// from the user database).
    static var appSupport: String {
        if let e = ProcessInfo.processInfo.environment["TOKEN_MONITOR_APP_SUPPORT"], !e.isEmpty {
            return e
        }
        return FileManager.default.homeDirectoryForCurrentUser.path
            + "/Library/Application Support/TokenMonitor"
    }
    static var configFile: String { appSupport + "/config.json" }
    static var stateFile: String { appSupport + "/state.json" }
}

struct Config: Equatable {
    var bionicRoot = ""
    var modelsRoot = ""
    var apiBase = "http://127.0.0.1:1234"
    var includeSubSessions = false
    var maxGapSecondsForSpeed: Double = 1800
    /// Speed ceiling (t/s) for artifact detection in speed math.
    var maxPlausibleTps: Double = 1000
    var pricing: [String: Pricing] = [:]
    var defaultPricing: Pricing? = Pricing(inputPerM: 0.60, outputPerM: 2.40)

    static func == (lhs: Config, rhs: Config) -> Bool {
        lhs.bionicRoot == rhs.bionicRoot &&
        lhs.modelsRoot == rhs.modelsRoot &&
        lhs.apiBase == rhs.apiBase &&
        lhs.includeSubSessions == rhs.includeSubSessions &&
        lhs.maxGapSecondsForSpeed == rhs.maxGapSecondsForSpeed &&
        lhs.maxPlausibleTps == rhs.maxPlausibleTps &&
        lhs.pricing == rhs.pricing &&
        lhs.defaultPricing == rhs.defaultPricing
    }

    static func home() -> String {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    var resolvedBionicRoot: String {
        if let e = ProcessInfo.processInfo.environment["TOKEN_MONITOR_BIONIC_ROOT"], !e.isEmpty {
            return e
        }
        return bionicRoot.isEmpty ? Config.home() + "/.lmstudio/apps/bionic" : Config.expand(bionicRoot)
    }

    var resolvedModelsRoot: String {
        if let e = ProcessInfo.processInfo.environment["TOKEN_MONITOR_MODELS_ROOT"], !e.isEmpty {
            return e
        }
        return modelsRoot.isEmpty ? Config.home() + "/.lmstudio/models" : Config.expand(modelsRoot)
    }

    static func expand(_ s: String) -> String {
        s.hasPrefix("~") ? home() + String(s.dropFirst()) : s
    }

    func outputPerM(_ model: String) -> Double {
        (pricing[model] ?? defaultPricing)?.outputPerM ?? 0
    }

    func inputPerM(_ model: String) -> Double {
        (pricing[model] ?? defaultPricing)?.inputPerM ?? 0
    }

    static func load() -> Config {
        var c = Config()
        if let data = try? Data(contentsOf: URL(fileURLWithPath: Paths.configFile)),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let s = obj["bionicRoot"] as? String { c.bionicRoot = s }
            if let s = obj["modelsRoot"] as? String { c.modelsRoot = s }
            if let s = obj["apiBase"] as? String { c.apiBase = s }
            if let b = obj["includeSubSessions"] as? Bool { c.includeSubSessions = b }
            if let n = obj["maxGapSecondsForSpeed"] as? Double { c.maxGapSecondsForSpeed = n }
            if let n = obj["maxPlausibleTps"] as? Double { c.maxPlausibleTps = n }
            if let p = obj["pricing"] as? [String: Any] {
                for (k, v) in p {
                    if let d = v as? [String: Any] {
                        c.pricing[k] = Pricing(
                            inputPerM: (d["inputPerM"] as? Double) ?? 0,
                            outputPerM: (d["outputPerM"] as? Double) ?? 0)
                    }
                }
            }
            if let dp = obj["defaultPricing"] as? [String: Any] {
                c.defaultPricing = Pricing(
                    inputPerM: (dp["inputPerM"] as? Double) ?? 0.60,
                    outputPerM: (dp["outputPerM"] as? Double) ?? 2.40)
            }
        }
        return c
    }

    static func save(_ c: Config) {
        try? FileManager.default.createDirectory(atPath: Paths.appSupport, withIntermediateDirectories: true)
        var obj: [String: Any] = [
            "bionicRoot": c.bionicRoot,
            "modelsRoot": c.modelsRoot,
            "apiBase": c.apiBase,
            "includeSubSessions": c.includeSubSessions,
            "maxGapSecondsForSpeed": c.maxGapSecondsForSpeed,
            "maxPlausibleTps": c.maxPlausibleTps,
        ]
        if !c.pricing.isEmpty {
            obj["pricing"] = c.pricing.mapValues { ["inputPerM": $0.inputPerM, "outputPerM": $0.outputPerM] }
        }
        if let dp = c.defaultPricing {
            obj["defaultPricing"] = ["inputPerM": dp.inputPerM, "outputPerM": dp.outputPerM]
        }
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: Paths.configFile), options: .atomic)
        }
    }

    static func writeTemplateIfNeeded() {
        guard !FileManager.default.fileExists(atPath: Paths.configFile) else { return }
        try? FileManager.default.createDirectory(atPath: Paths.appSupport, withIntermediateDirectories: true)
        let template = """
        {
          "bionicRoot": "~/.lmstudio/apps/bionic",
          "modelsRoot": "~/.lmstudio/models",
          "apiBase": "http://127.0.0.1:1234",
          "includeSubSessions": false,
          "maxGapSecondsForSpeed": 1800,
          "maxPlausibleTps": 1000,
          "defaultPricing": { "inputPerM": 0.60, "outputPerM": 2.40 },
          "pricing": {}
        }
        """
        try? template.data(using: .utf8)?.write(to: URL(fileURLWithPath: Paths.configFile))
    }
}

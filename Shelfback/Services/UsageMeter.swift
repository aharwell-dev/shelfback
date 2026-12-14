import Foundation

/// What each Claude feature costs, kept on this device: tokens and an approximate dollar
/// figure per month and per feature, so the owner can see where API credit goes.
enum ClaudeFeature: String, CaseIterable, Codable, Sendable {
    case scan, research, suggest, cover, search, classNumber, synopsis

    var label: String {
        switch self {
        case .scan: return "Spine reading"
        case .research: return "Catalog research"
        case .suggest: return "Finding possible books"
        case .cover: return "Reading covers"
        case .search: return "Ask (catalog search)"
        case .classNumber: return "Class numbers"
        case .synopsis: return "Bookcase descriptions"
        }
    }
}

/// Published per-million-token prices, used for an approximate cost. Unknown models are priced as Opus.
enum ClaudePricing {
    struct Rates { let input, output, cacheWrite, cacheRead: Double }

    static func rates(for model: String) -> Rates {
        if model.hasPrefix("claude-haiku") { return Rates(input: 0.10, output: 0.50, cacheWrite: 0.125, cacheRead: 0.01) }
        if model.hasPrefix("claude-sonnet") { return Rates(input: 2, output: 10, cacheWrite: 2.5, cacheRead: 0.10) }
        if model.hasPrefix("claude-fable") || model.hasPrefix("claude-mythos") {
            return Rates(input: 8, output: 40, cacheWrite: 10, cacheRead: 0.20)
        }
        return Rates(input: 4, output: 20, cacheWrite: 5, cacheRead: 0.20)
    }

    /// Dollars per web search.
    static let perSearch = 0.01
}

struct UsageCounts: Codable, Sendable {
    var calls = 0
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0
    var searches = 0
    var cost = 0.0

    var tokens: Int { input + output + cacheRead + cacheWrite }

    mutating func add(_ o: UsageCounts) {
        calls += o.calls; input += o.input; output += o.output
        cacheRead += o.cacheRead; cacheWrite += o.cacheWrite; searches += o.searches; cost += o.cost
    }
}

/// Thread-safe monthly tallies, stored as a small JSON file in Application Support.
final class UsageMeter: @unchecked Sendable {
    static let shared = UsageMeter()

    struct Store: Codable {
        /// "yyyy-MM" → feature → counts.
        var months: [String: [String: UsageCounts]] = [:]
        /// "yyyy-MM" → number of shelf scans started.
        var scans: [String: Int] = [:]
    }

    private let lock = NSLock()
    private var store: Store
    private let url: URL

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("claude-usage.json")
        store = (try? JSONDecoder().decode(Store.self, from: Data(contentsOf: url))) ?? Store()
    }

    static func monthKey(_ date: Date = .now) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: date)
        return String(format: "%04ld-%02ld", c.year ?? 0, c.month ?? 0)
    }

    /// Records the `usage` object of a Messages API response.
    func record(_ feature: ClaudeFeature, model: String, usage: [String: Any]) {
        var c = UsageCounts()
        c.calls = 1
        c.input = usage["input_tokens"] as? Int ?? 0
        c.output = usage["output_tokens"] as? Int ?? 0
        c.cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
        c.cacheWrite = usage["cache_creation_input_tokens"] as? Int ?? 0
        c.searches = (usage["server_tool_use"] as? [String: Any])?["web_search_requests"] as? Int ?? 0
        let r = ClaudePricing.rates(for: model)
        c.cost = (Double(c.input) * r.input + Double(c.output) * r.output +
                  Double(c.cacheWrite) * r.cacheWrite + Double(c.cacheRead) * r.cacheRead) / 1_000_000
                 + Double(c.searches) * ClaudePricing.perSearch
        mutate { s in
            s.months[Self.monthKey(), default: [:]][feature.rawValue, default: UsageCounts()].add(c)
        }
    }

    func countScan() { mutate { $0.scans[Self.monthKey(), default: 0] += 1 } }

    func snapshot() -> Store { lock.lock(); defer { lock.unlock() }; return store }

    func reset() { mutate { $0 = Store() } }

    private func mutate(_ change: (inout Store) -> Void) {
        lock.lock()
        change(&store)
        let data = try? JSONEncoder().encode(store)
        lock.unlock()
        if let data { try? data.write(to: url, options: .atomic) }
    }
}

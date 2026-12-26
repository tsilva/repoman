import Foundation
import CryptoKit

/// Evaluate the host's read-only projections without invoking repository code.
struct FleetReview {
    enum Mode: String, Codable { case health, telemetry, costs, all }
    enum Status: String, Codable { case finding, incomplete, verified, info }
    struct Item: Encodable {
        let area: Mode
        let scope, check: String
        let status: Status
        let detail: String
        var values: [String: Double]?
    }
    struct Report: Encodable {
        let schema = 1
        let mode: Mode
        var checked: String?
        var snapshot: String?
        var eligible = 0, held = 0
        var items: [Item] = []
        var decisions: [Decision] = []
        var exitCode: Int32 {
            if items.contains(where: { $0.status == .finding }) { return 1 }
            return items.contains(where: { $0.status == .incomplete }) ? 3 : 0
        }
        mutating func add(_ area: Mode, _ scope: String, _ check: String, _ status: Status,
                          _ detail: String, _ values: [String: Double]? = nil) {
            items.append(Item(area: area, scope: scope, check: check, status: status, detail: detail, values: values))
        }
        func output(json: Bool) throws {
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                FileHandle.standardOutput.write(try encoder.encode(self))
                print("")
                return
            }
            print("Fleet review · \(mode.rawValue) · \(checked ?? "no fleet snapshot") · \(eligible) eligible · \(held) held")
            for group in decisions {
                print("[review] \(group.audience) · \(group.effect) · \(group.action) · \(group.members.map(\.label).joined(separator: ", "))")
            }
            for item in items {
                let metrics = (item.values ?? [:]).sorted { $0.key < $1.key }.map {
                    "\($0.key)=\(String(format: "%.4g", $0.value))"
                }
                print((["[\(item.status.rawValue)]", item.scope, item.check, item.detail] + metrics).joined(separator: " "))
            }
        }
    }

    struct Options {
        let mode: Mode
        var json = false, requests = false
        var repos = Set<String>(), excluded = Set<String>(), providers = Set<String>(), hosts = Set<String>()
        var root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/RepoMan/Maintenance/state")
        var evidence: String?
        init(_ args: [String]) throws {
            guard let first = args.first, let selected = Mode(rawValue: first), args.count % 2 == 1 else { throw invalid }
            mode = selected
            var seen = Set<String>()
            for i in stride(from: 1, to: args.count, by: 2) {
                let key = args[i], value = args[i+1], lower = value.lowercased()
                guard !value.isEmpty, !value.hasPrefix("--"), seen.insert(key + "\0" + lower).inserted else { throw invalid }
                switch key {
                case "--format" where value == "requests" && seen.insert(key).inserted: requests = true
                case "--format" where ["text", "json"].contains(value) && seen.insert(key).inserted: json = value == "json"
                case "--state-dir" where seen.insert(key).inserted: root = URL(fileURLWithPath: value)
                case "--evidence" where evidence == nil: evidence = value
                case "--repo" where validName(value): repos.insert(lower)
                case "--exclude" where validName(value): excluded.insert(lower)
                case "--host" where validHost(lower) && mode != .costs: hosts.insert(lower)
                case "--provider" where vendors.contains(lower) && (mode == .costs || mode == .all):
                    providers.insert(lower)
                default: throw invalid
                }
            }
            guard repos.isDisjoint(with: excluded) else { throw invalid }
        }
    }

    static let vendors = ["vercel", "cloudflare", "neon"]
    static let invalid = RepoManCLI.CLIError.argument("Invalid review mode, filter or option.")
    static let malformed = RepoManCLI.CLIError.argument("Invalid review data. Check the snapshot and observation schema.")
    static func validName(_ s: String) -> Bool {
        ![".", ".."].contains(s) && s.wholeMatch(of: #/[a-zA-Z0-9._-]{1,100}/#) != nil
    }
    static func validHost(_ s: String) -> Bool {
        s.utf8.count <= 253 && s.contains(".") && s.split(separator: ".", omittingEmptySubsequences: false)
            .allSatisfy { $0.wholeMatch(of: #/[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/#) != nil }
    }
    static func sha(_ s: String?) -> Bool { s?.wholeMatch(of: #/[0-9a-f]{40}/#) != nil }
    static func read(_ url: URL?, limit: Int = 32_000_000) throws -> Data {
        let handle: FileHandle
        if let url {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else { throw malformed }
            handle = try FileHandle(forReadingFrom: url)
        } else { handle = .standardInput }
        defer { if url != nil { try? handle.close() } }
        var result = Data()
        while let chunk = try handle.read(upToCount: min(65536, limit + 1 - result.count)), !chunk.isEmpty {
            result.append(chunk)
            guard result.count <= limit else { throw malformed }
        }
        return result
    }

    // Match workflow_impact.digest (Python json.dumps, sorted keys, ASCII escaping).
    // Only the issue/proposal identity fields participate in this existing checksum.
    static func canonical(_ value: Any) throws -> String {
        if let s = value as? String {
            var out = "\""
            for c in s.utf16 {
                switch c {
                case 34: out += "\\\""
                case 92: out += "\\\\"
                case 8: out += "\\b"
                case 9: out += "\\t"
                case 10: out += "\\n"
                case 12: out += "\\f"
                case 13: out += "\\r"
                case 32...126: out.append(Character(UnicodeScalar(c)!))
                default: out += String(format: "\\u%04x", c)
                }
            }
            return out + "\""
        }
        if let d = value as? [String: Any] {
            let pairs = try d.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.map {
                try canonical($0) + ": " + canonical(d[$0]!)
            }
            return "{" + pairs.joined(separator: ", ") + "}"
        }
        if let a = value as? [Any] { return try "[" + a.map(canonical).joined(separator: ", ") + "]" }
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            return n.stringValue
        }
        if value is NSNull { return "null" }
        throw malformed
    }

    struct Health: Decodable {
        let status: String
        let checked, started: String?
        let active: Int?
    }
    struct Snapshot: Decodable {
        let schema: Int
        let checked, snapshot, revision: String
        let repositories: [Row]
        let batches: [Batch]
        let proposed: [Comparison]
        let members: [String: String]
        let signals: [String: Signal]
        let coverage: [String]
        struct Signal: Decodable {
            let head: String?
            let pulls: [PullSignal]?
        }
        struct PullSignal: Decodable {
            let head, base, baseTree, headTree, checks: String
            let number: Int
        }
    }
    struct Row: Decodable {
        let repo: String
        let id: Int
        let head, blocked, ci, proposal, branch: String?
        let registered, workflows: [String]?
        let observeOnly, fork, archived, isArchived: Bool?
        let `private`: Bool?
        let hosts, gaps, findings, onboarding: [String]?
        let telemetry: [String: [String: String]]?
        let privateCI: [String: String]?
        let advisories: Inventory?
        let dependabot: [PR]?
        let provider: Deployment?
        struct PR: Decodable {
            let number: Int
            let head, base, files: String?
            let truncated: Bool?
        }
        struct Inventory: Decodable { let checked: String; let alerts: [Alert] }
        struct Alert: Decodable { let id, package, severity, fixed: String; let number: Int }
        struct Deployment: Decodable {
            let verified, ready: Bool?
            let sha, run, evidenceTime, domainsChecked: String?
            let attempt: String?
            let verifiedAttempt: Int?
            let hosts: [String]?
        }
    }
    struct Observations: Decodable {
        var schema = 1
        var sites: [Site]?
        var usage: [Usage]?
        var live: Live?
        var reconciliation: Reconciliation?
        var charges: [Charge]?
    }
    let options: Options
    let now: Date
    let evidence: Observations
    var report: Report

    func age(_ time: String?) -> TimeInterval? {
        guard let time, let date = ISO8601DateFormatter().date(from: time), date <= now else { return nil }
        return now.timeIntervalSince(date)
    }
    func fresh(_ time: String?, hours: Int = 26) -> Bool {
        guard let elapsed = age(time) else { return false }
        return elapsed <= Double(hours * 3600)
    }
    static func run(_ args: [String]) throws -> Int32 {
        let options = try Options(args)
        let observations: Observations
        do {
            let local = options.root.appendingPathComponent("observations.json")
            let fallback = !options.requests && FileManager.default.fileExists(atPath: local.path) ? local.path : nil
            if let file = options.evidence ?? fallback {
                let data = try read(file == "-" ? nil : URL(fileURLWithPath: file), limit: 4_000_000)
                observations = try JSONDecoder().decode(Observations.self, from: data)
                guard observations.schema == 1 else { throw malformed }
                var sites = Set<[String]>()
                for site in observations.sites ?? [] {
                    guard validHost(site.host), sha(site.release),
                          sites.insert([site.host, site.release]).inserted,
                          (site.ga4?.pageViews ?? 0) >= 0, site.sentry?.pageViews == nil,
                          (site.issues ?? 0) >= 0 else { throw malformed }
                }
                guard (observations.usage ?? []).allSatisfy({ vendors.contains($0.provider) }) else { throw malformed }
            } else { observations = Observations() }
            var review = FleetReview(options: options, now: Date(), evidence: observations, report: Report(mode: options.mode))
            if options.requests {
                let rows = options.mode == .costs ? [] : try review.load()
                let targets = review.targets(rows)
                let plan = Plan(snapshot: review.report.snapshot, targets: targets, pulls: review.pulls(rows))
                FileHandle.standardOutput.write(try JSONEncoder().encode(plan))
                return 0
            }
            try review.evaluate()
            try review.report.output(json: options.json)
            return review.report.exitCode
        } catch { throw malformed }
    }

    mutating func evaluate() throws {
        let mode = options.mode
        var selected = Set<String>()
        let attributed = (evidence.usage ?? []).contains { row in
            guard let name = row.repo?.lowercased() else { return false }
            return !options.excluded.contains(name) && (options.providers.isEmpty || options.providers.contains(row.provider))
        }
        if mode != .costs || !options.repos.isEmpty || attributed {
            do {
                let rows = try load()
                selected = Set(rows.map { $0.repo.lowercased() })
                if mode == .health || mode == .all { reviewHealth(rows) }
                if mode == .telemetry || mode == .all {
                    reviewTelemetry(rows)
                    try reviewLive(rows)
                }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                report.add(mode, "fleet", "snapshot", .incomplete, "No local review. Supply a current state directory.")
            }
        }
        if mode == .costs || mode == .all { try reviewCosts(selected: selected) }
    }

    mutating func load() throws -> [Row] {
        let decoder = JSONDecoder()
        let health = try decoder.decode(Health.self, from: Self.read(options.root.appendingPathComponent("health.json")))
        if health.status == "running" {
            let message = (age(health.started) ?? .infinity) <= 5400 ? "Review in progress" : "Review stalled or time unknown"
            report.add(options.mode, "fleet", "scanner", .incomplete, message)
            return []
        }
        guard ["review","discovery"].contains(health.status), fresh(health.checked, hours: 2) else {
            report.add(options.mode, "fleet", "scanner", .incomplete, "Failed or overdue discovery")
            return []
        }
        let data = try Self.read(options.root.appendingPathComponent("state.json"))
        let s = try decoder.decode(Snapshot.self, from: data)
        guard s.schema == 1, Self.sha(s.revision), let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Self.malformed }
        let fields = ["checked","checker","policy","issues","batches","signals","proposed"]
        let parts = fields.compactMap { raw[$0] }
        let hash = try SHA256.hash(data: Data(Self.canonical(parts).utf8)).map { String(format: "%02x", $0) }.joined()
        guard parts.count == fields.count, hash == s.snapshot else { throw Self.malformed }
        guard fresh(s.checked), health.active == s.repositories.count, !s.repositories.isEmpty,
              (health.status == "discovery" ? (age(health.checked) ?? .infinity) <= (age(s.checked) ?? 0) : health.checked == s.checked) else {
            report.add(options.mode, "fleet", "snapshot", .incomplete, "Stale report or changed inventory")
            return []
        }
        report.checked = s.checked
        report.snapshot = hash
        let names = Set(s.repositories.map { $0.repo.lowercased() })
        guard names.count == s.repositories.count, s.members.count == names.count,
              s.repositories.allSatisfy({ Self.validName($0.repo) && $0.id > 0 && s.members[String($0.id)] == $0.repo })
        else { throw Self.malformed }
        if !s.coverage.isEmpty && options.repos.isEmpty && options.hosts.isEmpty {
            report.add(options.mode, "fleet", "coverage", .incomplete, "\(s.coverage.count) inventory gaps. See the private report.")
        }
        var rows: [Row] = []
        for row in s.repositories.sorted(by: { $0.repo < $1.repo }) {
            let name = row.repo.lowercased()
            guard !options.excluded.contains(name), row.archived != true, row.isArchived != true,
                  options.repos.isEmpty || options.repos.contains(name),
                  options.hosts.isEmpty || !options.hosts.isDisjoint(with: row.hosts ?? []) else { continue }
            if row.fork == true || row.observeOnly == true {
                report.held += 1
                report.add(options.mode, name, "scope", .info, "Observation only")
                continue
            }
            guard row.blocked == nil, Self.sha(row.head), s.signals[row.repo]?.head == row.head,
                  row.private != nil, row.hosts?.allSatisfy(Self.validHost) == true,
                  row.gaps != nil, row.findings != nil else {
                report.held += 1
                report.add(options.mode, name, "scope", .incomplete, "Blocked, incomplete or changed inputs")
                continue
            }
            rows.append(row)
        }
        report.eligible = rows.count
        if rows.isEmpty || !options.repos.isSubset(of: Set(rows.map { $0.repo.lowercased() })) ||
            !options.hosts.isSubset(of: Set(rows.flatMap { $0.hosts ?? [] })) {
            report.add(options.mode, "fleet", "selection", .incomplete, "One or more requested targets are unavailable")
        }
        if !options.requests && (options.mode == .health || options.mode == .all) {
            try reconcile(rows, snapshot: s)
        }
        return rows
    }
}

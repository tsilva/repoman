import Foundation

/// Repository-owned preferences are data, never executable configuration.
struct RepositoryCheckPolicy: Decodable, Sendable {
    var version = 1
    var exceptions: [String: [String: String]] = [:]
    var stashAgeDays = 30
    var maximumTrackedFileBytes = 10_485_760
    var notebooks = NotebookPolicy()
    var ci = CIPolicy()
    var requiredFiles = RequiredFile.defaults
    var staleBranchAgeDays = Self.defaultStaleBranchAgeDays
    var generatedFilePaths: [String] = []
    var websitePolicy = WebsitePolicy()
    var privateNamePrefixes: [String] = []

    static let defaultStaleBranchAgeDays = 90

    struct WebsitePolicy: Decodable, Sendable {
        var allowedDomains: [String] = []
        var searchConsoleProperty: String?
        var telemetryDefaults: [String: WebsiteDomains.TelemetryPolicy.Expectation] = [:]

        enum CodingKeys: String, CodingKey, CaseIterable { case allowedDomains, searchConsoleProperty, telemetryDefaults }
        init() {}
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            allowedDomains = try values.decodeIfPresent([String].self, forKey: .allowedDomains) ?? []
            searchConsoleProperty = try values.decodeIfPresent(String.self, forKey: .searchConsoleProperty)
            if values.contains(.telemetryDefaults) {
                telemetryDefaults = try values.decode([String: WebsiteDomains.TelemetryPolicy.Expectation].self, forKey: .telemetryDefaults)
            }
        }

        func telemetryDefault(for service: String, path: String = "/") -> WebsiteDomains.TelemetryPolicy {
            let expectation = telemetryDefaults[service] ?? .required
            let reason = expectation == .required ? nil : "Inherited default in websitePolicy.telemetryDefaults."
            return .init(expectation: expectation, path: path, exceptionReason: reason)
        }

        func permitsDomain(_ host: String) -> Bool {
            WebsiteDomains.validProductionHost(host) && (allowedDomains.isEmpty || allowedDomains.contains { Self.matches(host, under: $0) })
        }

        static func matches(_ host: String, under apex: String) -> Bool {
            host == apex || host.hasSuffix("." + apex)
        }

        static func propertyDomain(_ property: String) -> String? {
            let prefix = "sc-domain:"
            guard property.hasPrefix(prefix) else { return nil }
            let domain = String(property.dropFirst(prefix.count))
            return WebsiteDomains.validProductionHost(domain) ? domain : nil
        }
    }

    struct RequiredFile: Decodable, Sendable {
        let name: String
        let names: [String]
        let severity: IssueSeverity
        let caseInsensitive: Bool
        let allowExtensions: Bool

        init(name: String, names: [String], severity: IssueSeverity, caseInsensitive: Bool = false, allowExtensions: Bool = false) {
            self.name = name; self.names = names; self.severity = severity
            self.caseInsensitive = caseInsensitive; self.allowExtensions = allowExtensions
        }

        enum CodingKeys: String, CodingKey, CaseIterable { case name, names, severity, caseInsensitive, allowExtensions }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(name: try values.decode(String.self, forKey: .name), names: try values.decode([String].self, forKey: .names),
                      severity: try values.decodeIfPresent(IssueSeverity.self, forKey: .severity) ?? .attention,
                      caseInsensitive: try values.decodeIfPresent(Bool.self, forKey: .caseInsensitive) ?? false,
                      allowExtensions: try values.decodeIfPresent(Bool.self, forKey: .allowExtensions) ?? false)
        }

        static let defaults: [Self] = [
            .init(name: "README", names: ["README", "README.md", "README.markdown", "README.rst", "README.txt", "README.adoc"],
                  severity: .attention, caseInsensitive: true),
            .init(name: ".gitignore", names: [".gitignore"], severity: .information),
            .init(name: "LICENSE", names: ["LICENSE", "LICENCE", "COPYING"], severity: .information,
                  caseInsensitive: true, allowExtensions: true)
        ]

        func isPresent(in files: [String]) -> Bool {
            let accepted = caseInsensitive ? names.map { $0.lowercased() } : names
            return files.contains { file in
                let candidate = caseInsensitive ? file.lowercased() : file
                return accepted.contains { candidate == $0 || (allowExtensions && candidate.hasPrefix($0 + ".")) }
            }
        }

        func isValid() -> Bool {
            func isFilename(_ name: String) -> Bool {
                name != "." && name != ".." && CheckSupport.matches(name, #"\A[A-Za-z0-9_.-]{1,128}\z"#)
            }
            return isFilename(name) && (1...32).contains(names.count) && names.allSatisfy(isFilename)
        }
    }

    static let inheritedSettings = [
        "files.required": ["requiredFiles"], "git.oldStashes": ["stashAgeDays"],
        "files.oversized": ["maximumTrackedFileBytes"], "notebooks.hygiene": ["notebooks"],
        "ci.coverage": ["ci", "components"], "ci.expectedChecks": ["ci", "expectedChecks"],
        "git.staleBranches": ["staleBranchAgeDays"], "files.generatedTracked": ["generatedFilePaths"],
        "website.domains": ["websitePolicy", "allowedDomains"], "website.sentry": ["websitePolicy", "allowedDomains"],
        "website.analytics": ["websitePolicy", "allowedDomains"], "website.sitemap": ["websitePolicy", "allowedDomains"],
        "website.lighthouseCI": ["websitePolicy", "allowedDomains"], "website.sitemapSubmission": ["websitePolicy"],
        "github.privateVisibility": ["privateNamePrefixes"]
    ]

    struct CIPolicy: Decodable, Sendable {
        struct Component: Decodable, Sendable {
            let path: String
            var ecosystem = "generic"
            var requires = ["any"]
            enum CodingKeys: String, CodingKey { case path, ecosystem, requires }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                let raw = try c.decode(String.self, forKey: .path)
                guard !raw.split(separator: "/").contains("..") else { throw InspectionError.blocked("CI component paths cannot contain parent traversal.") }
                path = (raw as NSString).standardizingPath
                ecosystem = try c.decodeIfPresent(String.self, forKey: .ecosystem) ?? "generic"
                requires = try c.decodeIfPresent([String].self, forKey: .requires) ?? ["any"]
            }
        }
        struct Command: Decodable, Sendable {
            let id: String
            let arguments: [String]
            let workingDirectory: String

            enum CodingKeys: String, CodingKey, CaseIterable { case id, command, workingDirectory }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                let id = try values.decode(String.self, forKey: .id)
                let command = try values.decode(String.self, forKey: .command)
                let directory = try values.decodeIfPresent(String.self, forKey: .workingDirectory) ?? "."
                guard CheckSupport.matches(id, #"\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z"#),
                      command.utf8.count <= 512, let arguments = WorkflowCoverage.literalCommand(command),
                      directory.utf8.count <= 240,
                      !directory.split(separator: "/").contains(".."),
                      !directory.contains(where: { $0.isNewline || $0 == "\\" }),
                      let normalizedDirectory = WorkflowCoverage.normalizedDirectory(directory) else {
                    throw InspectionError.blocked("Invalid CI command declaration. Use an ID, a literal command and a repository-relative working directory.")
                }
                self.id = id
                self.arguments = arguments
                workingDirectory = normalizedDirectory
            }
        }
        struct ExpectedCheck: Decodable, Sendable {
            let name: String
            let workflow: String?
            let event: String?
            let app: String?
            let acceptedConclusions: [String]
            enum CodingKeys: String, CodingKey { case name, workflow, event, app, acceptedConclusions }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                name = try c.decode(String.self, forKey: .name)
                workflow = try c.decodeIfPresent(String.self, forKey: .workflow)
                event = try c.decodeIfPresent(String.self, forKey: .event)
                app = try c.decodeIfPresent(String.self, forKey: .app)
                acceptedConclusions = try c.decodeIfPresent([String].self, forKey: .acceptedConclusions) ?? ["SUCCESS"]
            }
        }
        var commands: [Command]?
        var components: [Component]?
        var expectedChecks: [ExpectedCheck] = []
        enum CodingKeys: String, CodingKey { case commands, components, expectedChecks }
        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if c.contains(.commands) { commands = try c.decode([Command].self, forKey: .commands) }
            components = try c.decodeIfPresent([Component].self, forKey: .components)
            expectedChecks = try c.decodeIfPresent([ExpectedCheck].self, forKey: .expectedChecks) ?? []
        }
        func validate() throws {
            if let commands {
                guard (1...64).contains(commands.count), Set(commands.map(\.id)).count == commands.count else {
                    throw InspectionError.blocked("Declare 1 to 64 CI commands with unique IDs.")
                }
            }
            let kinds: Set<String> = ["any", "test", "build", "lint", "typecheck"]
            guard expectedChecks.count <= 64, components.map({ !$0.isEmpty && $0.count <= 64 }) ?? true,
                  components?.allSatisfy({ !$0.path.isEmpty && !$0.path.hasPrefix("/") && !$0.path.split(separator: "/").contains("..") && !$0.path.contains(where: { "$*?\\{}~".contains($0) }) && ["generic", "python", "javascript", "swift"].contains($0.ecosystem) && !$0.requires.isEmpty && Set($0.requires).isSubset(of: kinds) }) ?? true,
                  expectedChecks.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.name.count <= 200 && !$0.acceptedConclusions.isEmpty && Set($0.acceptedConclusions).isSubset(of: ["SUCCESS", "SKIPPED", "NEUTRAL"]) && [$0.workflow, $0.event, $0.app].allSatisfy { $0.map { !$0.isEmpty && $0.count <= 200 } ?? true } }) else {
                throw InspectionError.blocked("Invalid CI component or expected-check policy.")
            }
            let componentIDs = components?.map { $0.path + "#" + $0.ecosystem } ?? []
            guard Set(componentIDs).count == componentIDs.count else { throw InspectionError.blocked("Duplicate CI component identity.") }
            let identities = expectedChecks.map { [$0.name, $0.workflow ?? "*", $0.event ?? "*", $0.app ?? "*"].joined(separator: "\u{1f}") }
            guard Set(identities).count == identities.count else { throw InspectionError.blocked("Duplicate expected CI check identity.") }
        }
    }
    struct NotebookPolicy: Decodable, Sendable {
        var enabled = false
        var maximumOutputBytes = 262_144
        enum CodingKeys: String, CodingKey { case enabled, maximumOutputBytes }
        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
            maximumOutputBytes = try c.decodeIfPresent(Int.self, forKey: .maximumOutputBytes) ?? 262_144
        }
    }
    enum CodingKeys: String, CodingKey, CaseIterable {
        case version, exceptions, stashAgeDays, maximumTrackedFileBytes, notebooks, ci, requiredFiles
        case staleBranchAgeDays, generatedFilePaths, websitePolicy, privateNamePrefixes
    }
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        exceptions = try c.decodeIfPresent([String: [String: String]].self, forKey: .exceptions) ?? [:]
        stashAgeDays = try c.decodeIfPresent(Int.self, forKey: .stashAgeDays) ?? 30
        maximumTrackedFileBytes = try c.decodeIfPresent(Int.self, forKey: .maximumTrackedFileBytes) ?? 10_485_760
        notebooks = try c.decodeIfPresent(NotebookPolicy.self, forKey: .notebooks) ?? NotebookPolicy()
        ci = try c.decodeIfPresent(CIPolicy.self, forKey: .ci) ?? CIPolicy()
        if c.contains(.requiredFiles) { requiredFiles = try c.decode([RequiredFile].self, forKey: .requiredFiles) }
        staleBranchAgeDays = try c.decodeIfPresent(Int.self, forKey: .staleBranchAgeDays) ?? Self.defaultStaleBranchAgeDays
        generatedFilePaths = try c.decodeIfPresent([String].self, forKey: .generatedFilePaths) ?? []
        websitePolicy = try c.decodeIfPresent(WebsitePolicy.self, forKey: .websitePolicy) ?? WebsitePolicy()
        if c.contains(.privateNamePrefixes) {
            privateNamePrefixes = try c.decode([String].self, forKey: .privateNamePrefixes).map { $0.lowercased() }
        }
    }
    static func load(_ context: RepositoryInspectionContext) throws -> Self {
        let local = try RepoManManifest.object(context)
        guard let shared = context.ownerPolicy?.data else { return try decode(local) }
        let keys = Set(inheritedSettings.values.compactMap(\.first))
        let defaults = try RepoManManifest.object(shared).filter { keys.contains($0.key) }
        var policy = try decode(overlay(defaults, with: local))
        if let inherited = defaults[CodingKeys.privateNamePrefixes.rawValue] as? [String] {
            policy.privateNamePrefixes = Set(policy.privateNamePrefixes + inherited.map { $0.lowercased() }).sorted()
        }
        return policy
    }

    func matchingPrivateNamePrefix(_ name: String) -> String? {
        let name = name.lowercased()
        return (["private-"] + privateNamePrefixes).first { name.hasPrefix($0) }
    }

    private static func overlay(_ defaults: [String: Any], with overrides: [String: Any]) -> [String: Any] {
        defaults.merging(overrides) { base, local in
            guard let inherited = base as? [String: Any], let override = local as? [String: Any] else { return local }
            return overlay(inherited, with: override)
        }
    }

    static func decode(_ object: [String: Any]) throws -> Self {
        let allowed = Set(CodingKeys.allCases.map(\.rawValue) + ["short-name", "tagline", "github-url", "vercel-project-id", "websites", "productionVariableExceptions"])
        guard Set(object.keys).isSubset(of: allowed),
              (object["websitePolicy"] as? [String: Any]).map({ Set($0.keys).isSubset(of: WebsitePolicy.CodingKeys.allCases.map(\.rawValue)) }) ?? true,
              (object["notebooks"] as? [String: Any]).map({ Set($0.keys).isSubset(of: ["enabled", "maximumOutputBytes"]) }) ?? true,
              (object["requiredFiles"] as? [[String: Any]])?.allSatisfy({ Set($0.keys).isSubset(of: RequiredFile.CodingKeys.allCases.map(\.rawValue)) }) ?? true else {
            throw InspectionError.blocked("Unsupported .repoman.json fields.")
        }
        if let ci = object["ci"] as? [String: Any] {
            guard Set(ci.keys).isSubset(of: ["commands", "components", "expectedChecks"]),
                  (ci["commands"] as? [[String: Any]])?.allSatisfy({ Set($0.keys).isSubset(of: CIPolicy.Command.CodingKeys.allCases.map(\.rawValue)) }) ?? true,
                  (ci["components"] as? [[String: Any]])?.allSatisfy({ Set($0.keys).isSubset(of: ["path", "ecosystem", "requires"]) }) ?? true,
                  (ci["expectedChecks"] as? [[String: Any]])?.allSatisfy({ Set($0.keys).isSubset(of: ["name", "workflow", "event", "app", "acceptedConclusions"]) }) ?? true else { throw InspectionError.blocked("Unsupported CI policy fields.") }
        }
        let policy = try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: object))
        guard policy.version == 1, (1...3650).contains(policy.stashAgeDays), (1...3650).contains(policy.staleBranchAgeDays),
              (1024...1_073_741_824).contains(policy.maximumTrackedFileBytes),
              (1024...8_388_608).contains(policy.notebooks.maximumOutputBytes),
              policy.exceptions.values.allSatisfy({ $0.values.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }) else {
            throw InspectionError.blocked("Invalid .repoman.json version, threshold, or exception reason.")
        }
        guard policy.requiredFiles.count <= 64, policy.requiredFiles.allSatisfy({ $0.isValid() }),
              Set(policy.requiredFiles.map { $0.name.lowercased() }).count == policy.requiredFiles.count else {
            throw InspectionError.blocked("Invalid or duplicate requiredFiles rules in .repoman.json.")
        }
        guard policy.generatedFilePaths.count <= 64, Set(policy.generatedFilePaths).count == policy.generatedFilePaths.count,
              policy.generatedFilePaths.allSatisfy({ path in
                  path.utf8.count <= 240 && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                      $0 != "." && $0 != ".." && $0.lowercased() != ".git" && CheckSupport.matches(String($0), #"\A[A-Za-z0-9_.-]+\z"#)
                  }
              }) else { throw InspectionError.blocked("Invalid generatedFilePaths. Use unique literal repository-relative paths.") }
        let website = policy.websitePolicy
        guard website.allowedDomains.count <= 16, Set(website.allowedDomains).count == website.allowedDomains.count,
              website.allowedDomains.allSatisfy(WebsiteDomains.validProductionHost),
              website.searchConsoleProperty.map({ WebsitePolicy.propertyDomain($0) != nil }) ?? true else {
            throw InspectionError.blocked("Invalid websitePolicy. Use bare public domains and an sc-domain Search Console property.")
        }
        guard Set(website.telemetryDefaults.keys).isSubset(of: ["ga4", "sentry"]) else {
            throw InspectionError.blocked("Invalid websitePolicy.telemetryDefaults. Use ga4 or sentry.")
        }
        guard policy.privateNamePrefixes.count <= 32, Set(policy.privateNamePrefixes).count == policy.privateNamePrefixes.count,
              policy.privateNamePrefixes.allSatisfy({ CheckSupport.matches($0, #"\A[a-z0-9][a-z0-9_.-]{0,63}\z"#) }) else {
            throw InspectionError.blocked("Invalid privateNamePrefixes. Use unique literal repository-name prefixes.")
        }
        try policy.ci.validate()
        return policy
    }
}

enum OwnerCheckPolicy: Sendable {
    case available(Data, String)
    case absent(String)
    case skipped(String)
    case unavailable(String)

    var data: Data? {
        if case .available(let data, _) = self { return data }
        return nil
    }

    static func resolve(_ snapshot: RepositorySnapshot, remote: Bool) -> Self? {
        guard let repository = GitHubCI.repository(snapshot.remoteURL), repository.name.lowercased() != ".github" else { return nil }
        let label = repository.owner + "/.github"
        do {
            return try remote ? published(owner: repository.owner) : sibling(of: snapshot.url, owner: repository.owner)
        } catch {
            return .unavailable("Could not verify the shared .repoman.json in \(label). Check its availability and manifest validity.")
        }
    }

    static func validated(_ data: Data, source: String) throws -> Self {
        _ = try RepositoryCheckPolicy.decode(RepoManManifest.object(data))
        return .available(data, source)
    }

    private static func sibling(of checkout: URL, owner: String) throws -> Self {
        let shared = checkout.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent()
            .appendingPathComponent(".github", isDirectory: true)
        guard shared.resolvingSymlinksInPath().path == shared.path,
              FileManager.default.fileExists(atPath: shared.appendingPathComponent(".git").path) else {
            return .skipped("No verified sibling .github checkout. Use --remote to read the owner's published policy.")
        }
        let root = URL(fileURLWithPath: try GitRunner.text(["rev-parse", "--show-toplevel"], at: shared, timeout: 3), isDirectory: true)
        let origin = try GitRunner.text(["config", "--local", "--get", "remote.origin.url"], at: shared, timeout: 3)
        guard root.standardizedFileURL.resolvingSymlinksInPath().path == shared.path,
              let repository = GitHubCI.repository(origin), repository.name.lowercased() == ".github",
              repository.owner.lowercased() == owner.lowercased() else {
            return .skipped("The sibling .github checkout does not match the GitHub owner. Use --remote to read published policy.")
        }
        let snapshot = RepositorySnapshot(url: shared, name: ".github", branch: "", upstream: nil, remoteURL: origin,
            ahead: nil, behind: nil, changes: [], staleBranches: [], worktrees: [], commits: [])
        let context = RepositoryInspectionContext(snapshot: snapshot)
        let source = "\(owner)/.github local working tree"
        guard try context.exists(RepoManManifest.path) else { return .absent("No shared .repoman.json in the \(source).") }
        return try validated(context.readRegularFile(RepoManManifest.path, maximumBytes: 65_536, allowEmpty: false), source: source)
    }

    func coverage(for checkIDs: [String], local: [String: Any]) -> RepositoryCheckReport.Coverage {
        let status: String, reason: String, affected: [String]
        switch self {
        case .available(_, let source):
            status = "passed"; reason = "Shared .repoman.json read from \(source). Repository settings override shared policy."; affected = []
        case .absent(let detail): status = "not_applicable"; reason = detail; affected = []
        case .skipped(let detail): status = "skipped"; reason = detail; affected = []
        case .unavailable(let detail):
            affected = checkIDs.filter { id in
                if id == "github.privateVisibility" { return true }
                guard let path = RepositoryCheckPolicy.inheritedSettings[id], let value = local[path[0]] else { return true }
                if let nested = value as? [String: Any] {
                    if id == "ci.coverage", nested["commands"] != nil { return false }
                    if id == "website.analytics" || id == "website.sentry" {
                        let service = id == "website.analytics" ? "ga4" : "sentry"
                        let defaults = nested["telemetryDefaults"] as? [String: Any]
                        return nested["allowedDomains"] == nil || defaults?[service] == nil
                    }
                    if let key = path.dropFirst().first { return nested[key] == nil }
                    if id == "notebooks.hygiene" { return nested["enabled"] == nil || nested["maximumOutputBytes"] == nil }
                    if id == "website.sitemapSubmission" { return nested["allowedDomains"] == nil || nested["searchConsoleProperty"] == nil }
                }
                return false
            }
            status = affected.isEmpty ? "skipped" : "incomplete"; reason = detail
        }
        return .init(id: "sharedPolicy", status: status, reason: reason, affectedCheckIDs: affected)
    }

    // Pin the blob read to the default-branch commit used for existence and file-mode checks.
    static let treeQuery = """
    query($owner: String!) {
      repository(owner: $owner, name: ".github") {
        nameWithOwner isArchived
        defaultBranchRef { target { ... on Commit { oid tree { entries { name mode } } } } }
      }
    }
    """
    static let blobQuery = """
    query($owner: String!, $ref: String!) {
      repository(owner: $owner, name: ".github") {
        object(expression: $ref) { ... on Blob { text byteSize isBinary } }
      }
    }
    """
    static func published(owner: String, run: ([String]) throws -> Data = { try GitHubCLI.run($0) }) throws -> Self {
        func repository(_ query: String, extra: [String] = []) throws -> [String: Any] {
            let data = try run(["api", "graphql", "--hostname", "github.com", "--raw-field", "owner=" + owner,
                                "--raw-field", "query=" + query] + extra)
            guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  ((payload["errors"] as? [Any]) ?? []).isEmpty,
                  let result = (payload["data"] as? [String: Any])?["repository"] as? [String: Any] else {
                throw InspectionError.blocked("GitHub did not return a readable owner policy repository.")
            }
            return result
        }
        let tree = try repository(treeQuery)
        guard (tree["nameWithOwner"] as? String)?.lowercased() == owner.lowercased() + "/.github", tree["isArchived"] as? Bool == false else {
            throw InspectionError.blocked("GitHub did not return the active owner policy repository.")
        }
        guard let target = (tree["defaultBranchRef"] as? [String: Any])?["target"] as? [String: Any],
              let sha = target["oid"] as? String, CheckSupport.matches(sha, #"\A[0-9a-f]{40}\z"#),
              let entries = (target["tree"] as? [String: Any])?["entries"] as? [[String: Any]], entries.count <= 200 else {
            throw InspectionError.blocked("GitHub did not return a bounded owner policy tree.")
        }
        let source = "\(owner)/.github@\(sha)"
        let manifests = entries.filter { $0["name"] as? String == RepoManManifest.path }
        guard !manifests.isEmpty else { return .absent("No shared .repoman.json in \(source).") }
        guard manifests.count == 1, let mode = manifests[0]["mode"] as? Int, [0o100644, 0o100755].contains(mode),
              let blob = try repository(blobQuery, extra: ["--raw-field", "ref=\(sha):\(RepoManManifest.path)"])["object"] as? [String: Any],
              blob["isBinary"] as? Bool == false, let text = blob["text"] as? String,
              let size = blob["byteSize"] as? Int, (1...65_536).contains(size), text.utf8.count == size else {
            throw InspectionError.blocked("The shared .repoman.json is unreadable or is not a bounded regular UTF-8 file.")
        }
        return try validated(Data(text.utf8), source: source)
    }
}

enum CheckSupport {
    typealias Inspector = @Sendable (RepositoryInspectionContext, RepositoryCheckPolicy) async throws -> [RepositoryFinding]
    static func check(_ id: String, _ title: String, _ category: IssueCategory, _ symbol: String,
                      inspect: @escaping Inspector) -> RepositoryCheck {
        RepositoryCheck(id: id, title: title, category: category, symbol: symbol, inspect: { context in
            let policy = try RepositoryCheckPolicy.load(context)
            return context.applyingExceptions(try await inspect(context, policy), policy: policy)
        })
    }
    /// A failure on one path must not discard evidence from other readable files.
    static func fileCheck(_ id: String, _ title: String, _ category: IssueCategory, _ symbol: String,
                          paths: @escaping @Sendable (RepositoryInspectionContext) throws -> [String] = { try $0.trackedPaths() },
                          inspect: @escaping @Sendable (RepositoryInspectionContext, RepositoryCheckPolicy, String) throws -> [RepositoryFinding]) -> RepositoryCheck {
        fileCheck(id, title, category, symbol, paths: paths, evaluate: { context, policy, path in
            .findings(try inspect(context, policy, path))
        })
    }
    /// Some documents can contain both known broken links and targets outside coverage.
    static func fileCheck(_ id: String, _ title: String, _ category: IssueCategory, _ symbol: String,
                          paths: @escaping @Sendable (RepositoryInspectionContext) throws -> [String],
                          evaluate: @escaping @Sendable (RepositoryInspectionContext, RepositoryCheckPolicy, String) throws -> RepositoryCheckResult) -> RepositoryCheck {
        RepositoryCheck(id: id, title: title, category: category, symbol: symbol, evaluate: { context in
            let policy = try RepositoryCheckPolicy.load(context)
            let paths = try paths(context)
            var findings: [RepositoryFinding] = [], reasons: [String] = [], failedPaths = 0
            for path in paths {
                do {
                    let result = try evaluate(context, policy, path)
                    findings += result.detectedFindings
                    switch result {
                    case .findings: break
                    case .partial(_, let reason), .unavailable(let reason), .notApplicable(let reason), .skipped(let reason):
                        failedPaths += 1
                        if reasons.count < 5 { reasons.append(reason) }
                    }
                }
                catch {
                    failedPaths += 1
                    if reasons.count < 5 { reasons.append(error.localizedDescription) }
                }
            }
            findings = context.applyingExceptions(findings, policy: policy)
            guard failedPaths > 0 else { return .findings(findings) }
            let remainder = failedPaths > reasons.count ? "\n\(failedPaths - reasons.count) additional paths could not be inspected." : ""
            return .partial(findings, reasons.joined(separator: "\n") + remainder)
        })
    }
    static func finding(_ context: RepositoryInspectionContext, _ id: String, _ subject: String, _ title: String,
                        _ evidence: String, _ category: IssueCategory = .setup, _ symbol: String = "checkmark.shield",
                        severity: IssueSeverity = .attention) -> RepositoryFinding {
        RepositoryFinding(repositoryID: context.snapshot.id, checkID: id, subject: subject, title: title,
                          evidence: evidence, category: category, severity: severity, symbol: symbol)
    }
    static func rootFiles(_ context: RepositoryInspectionContext) throws -> [String] {
        guard let files = context.snapshot.rootFiles else { throw InspectionError.blocked("Repository root files could not be inspected.") }
        return files
    }
    static func manifests(_ context: RepositoryInspectionContext) throws -> [String] {
        let roots = try rootFiles(context).filter { ["package.json", "pyproject.toml", "requirements.txt"].contains($0) }
        let nested = try context.trackedPaths(matching: [":(glob)**/package.json", ":(glob)**/pyproject.toml", ":(glob)**/requirements.txt"]).filter {
            ["package.json", "pyproject.toml", "requirements.txt"].contains(($0 as NSString).lastPathComponent) &&
            !$0.split(separator: "/").contains(where: { ["node_modules", ".venv", "vendor"].contains(String($0)) })
        }
        let paths = Set(roots + nested).sorted()
        guard paths.count <= 64 else { throw InspectionError.blocked("More than 64 dependency manifests need inspection.") }
        return paths
    }
    static func applicableManifests(_ context: RepositoryInspectionContext,
                                    names: Set<String> = ["package.json", "pyproject.toml", "requirements.txt"]) throws -> [String] {
        let paths = try manifests(context).filter { names.contains(($0 as NSString).lastPathComponent) }
        guard !paths.isEmpty else {
            throw InspectionError.notApplicable("No supported manifests found (" + names.sorted().joined(separator: ", ") + "). Other ecosystems are outside this check's scope.")
        }
        return paths
    }
    static func applicableWorkflows(_ context: RepositoryInspectionContext) throws -> [(String, String)] {
        let files = try workflows(context)
        guard !files.isEmpty else { throw InspectionError.notApplicable("No GitHub Actions workflows are present.") }
        return files
    }
    static func workflowPaths(_ context: RepositoryInspectionContext) throws -> [String] {
        try context.filenames(in: ".github/workflows").filter { ["yaml", "yml"].contains(($0 as NSString).pathExtension) }
            .map { ".github/workflows/" + $0 }
    }
    static func workflows(_ context: RepositoryInspectionContext) throws -> [(String, String)] {
        try workflowPaths(context).map { ($0, try context.readText($0)) }
    }
    static func matches(_ text: String, _ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
    static func captures(_ text: String, _ pattern: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (0..<match.numberOfRanges).map { index in Range(match.range(at: index), in: text).map { String(text[$0]) } ?? "" }
        }
    }
}

/// A deliberately limited configuration reader. Unsupported relevant syntax stays unavailable.
/// It handles scalar values, multiline arrays and inline tables, retaining the raw values for review.
struct InspectionConfig {
    let values: [String: String]
    static func withoutComment(_ text: String, requiresSeparator: Bool = false) -> String {
        var quote: Character?, escaped = false, result = ""
        for c in text {
            if escaped { result.append(c); escaped = false; continue }
            if c == "\\", quote == "\"" { escaped = true; result.append(c); continue }
            if let q = quote { if c == q { quote = nil } }
            else if c == "\"" || c == "'" { quote = c }
            else if c == "#", !requiresSeparator || result.last?.isWhitespace != false { break }
            result.append(c)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func toml(_ source: String, standaloneUV: Bool = false, allSections: Bool = false) throws -> Self {
        var values: [String: String] = [:], section = "", pending = "", arrayCounts: [String: Int] = [:]
        for raw in source.components(separatedBy: .newlines) {
            let line = withoutComment(raw)
            guard !line.isEmpty else { continue }
            if pending.isEmpty, line.hasPrefix("[") {
                guard line.hasSuffix("]") else { throw InspectionError.blocked("Unsupported TOML table syntax.") }
                if line.hasPrefix("[[") {
                    guard line.hasSuffix("]]") else { throw InspectionError.blocked("Unsupported TOML table syntax.") }
                    let name = String(line.dropFirst(2).dropLast(2))
                    let count = arrayCounts[name, default: 0]; arrayCounts[name] = count + 1
                    section = name + "." + String(count)
                } else { section = String(line.dropFirst().dropLast()) }
                continue
            }
            // These are the only sections interpreted by dependency checks.
            guard allSections || standaloneUV || section.isEmpty || section == "project" || section.hasPrefix("project.optional-dependencies") || section.hasPrefix("tool.uv") else { continue }
            pending += (pending.isEmpty ? "" : "\n") + line
            guard balanced(pending) else { continue }
            guard let equals = pending.firstIndex(of: "=") else { throw InspectionError.blocked("Unsupported TOML configuration.") }
            let key = String(pending[..<equals]).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            let value = String(pending[pending.index(after: equals)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !value.isEmpty, !value.contains("\"\"\""), !value.contains("'''"), !key.contains(" ") else {
                throw InspectionError.blocked("Unsupported TOML value syntax.")
            }
            let qualified = section.isEmpty ? key : section + "." + key
            guard values[qualified] == nil else { throw InspectionError.blocked("Duplicate TOML setting: " + qualified) }
            values[qualified] = value
            pending = ""
        }
        guard pending.isEmpty else { throw InspectionError.blocked("Incomplete TOML value.") }
        return Self(values: values)
    }
    static func yaml(_ source: String) throws -> Self {
        guard !source.contains("\t"), !CheckSupport.matches(source, #"(?m)^\s*(?:<<:|[^#\n]*:\s*[&*])"#) else {
            throw InspectionError.blocked("YAML anchors or tabs require manual review.")
        }
        var values: [String: String] = [:], parents: [(Int, String)] = []
        for raw in source.components(separatedBy: .newlines) {
            let line = withoutComment(raw, requiresSeparator: true)
            guard !line.isEmpty, line != "---" else { continue }
            let indent = raw.prefix { $0 == " " }.count
            while parents.last.map({ $0.0 >= indent }) == true { parents.removeLast() }
            if line.hasPrefix("- ") {
                guard let parent = parents.last else { throw InspectionError.blocked("Unsupported YAML sequence.") }
                values[parent.1, default: ""] += "\n" + String(line.dropFirst(2))
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { throw InspectionError.blocked("Unsupported YAML setting.") }
            let key = String(line[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            let path = (parents.last.map { $0.1 + "." } ?? "") + key
            guard values[path] == nil else { throw InspectionError.blocked("Duplicate YAML setting: " + path) }
            values[path] = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            parents.append((indent, path))
        }
        return Self(values: values)
    }
    static func ini(_ source: String) throws -> Self {
        var values: [String: String] = [:]
        for raw in source.components(separatedBy: .newlines) {
            let line = withoutComment(raw)
            guard !line.isEmpty, !line.hasPrefix(";") else { continue }
            guard let equals = line.firstIndex(of: "=") else { throw InspectionError.blocked("Unsupported npm configuration.") }
            let key = String(line[..<equals]).trimmingCharacters(in: .whitespaces)
            guard values[key] == nil else { throw InspectionError.blocked("Duplicate npm setting: " + key) }
            values[key] = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
        }
        return Self(values: values)
    }
    static func scalar(_ raw: String?) -> String? {
        guard var raw else { return nil }
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.count >= 2, (raw.first == "\"" && raw.last == "\"") || (raw.first == "'" && raw.last == "'") {
            return String(raw.dropFirst().dropLast())
        }
        return raw
    }
    private static func balanced(_ text: String) -> Bool {
        var quote: Character?, escaped = false, depth = 0
        for c in text {
            if escaped { escaped = false; continue }
            if c == "\\", quote == "\"" { escaped = true; continue }
            if let q = quote { if c == q { quote = nil }; continue }
            if c == "\"" || c == "'" { quote = c }
            else if c == "[" || c == "{" { depth += 1 }
            else if c == "]" || c == "}" { depth -= 1 }
        }
        return quote == nil && depth == 0
    }
}

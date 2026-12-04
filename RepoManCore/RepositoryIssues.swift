import Foundation

public enum IssueCategory: String, CaseIterable, Codable, Sendable {
    case git = "Git"
    case documentation = "Documentation"
    case setup = "Repository setup"
    case inspection = "Inspection"
    case ci = "CI"
}

public enum IssueSeverity: String, Codable, Sendable {
    case information, attention, blocked
}

public struct RepositoryFinding: Identifiable, Equatable, Codable, Sendable {
    public var id: String { repositoryID + "::" + checkID + "::" + subject }
    public let repositoryID: String
    public let checkID: String
    public let subject: String
    public let title: String
    public let evidence: String
    public let category: IssueCategory
    public let severity: IssueSeverity
    public let symbol: String
    public let detailsURL: URL?

    public init(repositoryID: String, checkID: String, subject: String = "", title: String,
                evidence: String, category: IssueCategory, severity: IssueSeverity = .attention,
                symbol: String, detailsURL: URL? = nil) {
        self.repositoryID = repositoryID
        self.checkID = checkID
        self.subject = subject
        self.title = title
        self.evidence = evidence
        self.category = category
        self.severity = severity
        self.symbol = symbol
        self.detailsURL = detailsURL
    }
}

/// A current finding or an incomplete check; no repair history participates in this list.
public struct RepositoryIssueListItem: Identifiable, Equatable, Sendable {
    public let finding: RepositoryFinding
    public let incompleteReason: String?
    public var isIncomplete: Bool { incompleteReason != nil }
    public var status: RepositoryIssueStatus {
        isIncomplete ? .incomplete : (finding.severity == .information ? .information : .finding)
    }
    public var id: String { isIncomplete ? "incomplete::" + finding.id : finding.id }

    public init(finding: RepositoryFinding) {
        self.finding = finding
        incompleteReason = nil
    }
    public init(incompleteCheck check: RepositoryCheck, repositoryID: String, reason: String) {
        finding = RepositoryFinding(repositoryID: repositoryID, checkID: check.id,
            title: check.id == "dependencies.lockfileDrift" ? "Manifest and lockfile consistency" : check.title,
            evidence: "Could not finish: " + reason, category: check.category,
            symbol: check.id == "dependencies.lockfileDrift" ? "lock" : check.symbol)
        incompleteReason = reason
    }
    public static func items(findings: [RepositoryFinding]) -> [Self] {
        findings.map { Self(finding: $0) }
    }

    /// Flat category order, then catalog check order; preserve each check's instance order.
    public static func sortedByCheckCategory(_ items: [Self], checks: [RepositoryCheck]) -> [Self] {
        let categories = Dictionary(uniqueKeysWithValues: IssueCategory.allCases.enumerated().map { ($0.element, $0.offset) })
        let checkOrder = Dictionary(uniqueKeysWithValues: checks.enumerated().map { ($0.element.id, $0.offset) })
        return items.enumerated().sorted { lhs, rhs in
            let leftCategory = categories[lhs.element.finding.category] ?? Int.max
            let rightCategory = categories[rhs.element.finding.category] ?? Int.max
            if leftCategory != rightCategory { return leftCategory < rightCategory }
            let leftCheck = checkOrder[lhs.element.finding.checkID] ?? Int.max
            let rightCheck = checkOrder[rhs.element.finding.checkID] ?? Int.max
            if leftCheck != rightCheck { return leftCheck < rightCheck }
            if lhs.element.finding.checkID != rhs.element.finding.checkID {
                return lhs.element.finding.checkID < rhs.element.finding.checkID
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }
}

public enum RepositoryIssueStatus: String, CaseIterable, Sendable {
    case finding, incomplete, information
    public static func counts(in items: [RepositoryIssueListItem]) -> [Self: Int] {
        items.reduce(into: [:]) { $0[$1.status, default: 0] += 1 }
    }
}

/// Register another check without adding cases to the repository or issue views.
public struct RepositoryCheck: Identifiable, Sendable {
    public var requiresRemoteAccess: Bool { ["ci.failing", "ci.expectedChecks", "ci.allowedActions", "dependencies.releaseAge", "dependencies.vulnerabilities"].contains(id) || id.hasPrefix("github.") || id.hasPrefix("website.") || RepositoryProductionDeliveryChecks.ids.contains(id) }
    static func result(_ findings: [RepositoryFinding], for id: String, snapshot: RepositorySnapshot) -> RepositoryCheckResult {
        let comparisons: Set<String> = ["git.push", "git.pull", "git.diverged", "git.unpublishedBranches", "git.upstream"]
        guard comparisons.contains(id), snapshot.upstream != nil || snapshot.remoteURL != nil,
              !snapshot.hasFreshRemoteComparison else { return .findings(findings) }
        let reason = (snapshot.fetchError == nil ? "Remote freshness is unknown" : "Remote refresh failed") +
            ": comparisons use local remote-tracking refs. Refresh remotes or rerun the CLI with --fetch before deciding whether to synchronize."
        let provisional = findings.map { finding in
            RepositoryFinding(repositoryID: finding.repositoryID, checkID: finding.checkID, subject: finding.subject,
                title: finding.title + " (provisional)", evidence: finding.evidence + "\n" + reason,
                category: finding.category, severity: .information, symbol: finding.symbol, detailsURL: finding.detailsURL)
        }
        return .partial(provisional, reason)
    }
    public let id: String
    public let title: String
    public let category: IssueCategory
    public let symbol: String
    public let detect: @Sendable (RepositorySnapshot) -> [RepositoryFinding]
    public let validityPeriod: TimeInterval
    public let requiresExtendedInspection: Bool
    public let inspect: @Sendable (RepositoryInspectionContext) async throws -> [RepositoryFinding]
    public let availability: @Sendable (RepositorySnapshot) -> String?
    /// Checks with content-dependent caching must read fresh inputs before reuse.
    public let usesContentCache: Bool
    public let evaluate: @Sendable (RepositoryInspectionContext) async throws -> RepositoryCheckResult

    public init(id: String, title: String, category: IssueCategory, symbol: String,
                validityPeriod: TimeInterval? = nil,
                availability: @escaping @Sendable (RepositorySnapshot) -> String? = { _ in nil },
                detect: @escaping @Sendable (RepositorySnapshot) -> [RepositoryFinding]) {
        self.id = id
        self.title = title
        self.category = category
        self.symbol = symbol
        self.validityPeriod = validityPeriod ?? Self.defaultValidityPeriod(for: id)
        self.requiresExtendedInspection = false
        self.detect = detect
        self.availability = availability
        usesContentCache = false
        self.inspect = { context in
            if let reason = availability(context.snapshot) { throw InspectionError.blocked(reason) }
            return detect(context.snapshot)
        }
        self.evaluate = { context in
            if let reason = availability(context.snapshot) { throw InspectionError.blocked(reason) }
            return Self.result(detect(context.snapshot), for: id, snapshot: context.snapshot)
        }
    }

    /// Use for checks needing content or asynchronous inspection. No UI or runner changes are needed.
    public init(id: String, title: String, category: IssueCategory, symbol: String,
                validityPeriod: TimeInterval? = nil,
                inspect: @escaping @Sendable (RepositoryInspectionContext) async throws -> [RepositoryFinding]) {
        self.id = id; self.title = title; self.category = category; self.symbol = symbol
        self.validityPeriod = validityPeriod ?? Self.defaultValidityPeriod(for: id)
        self.requiresExtendedInspection = true
        self.inspect = inspect
        detect = { _ in [] }
        availability = { _ in "This detector requires extended inspection." }
        usesContentCache = false
        evaluate = { context in Self.result(try await inspect(context), for: id, snapshot: context.snapshot) }
    }

    public init(id: String, title: String, category: IssueCategory, symbol: String,
                validityPeriod: TimeInterval = 3_600,
                snapshotFindings: @escaping @Sendable (RepositorySnapshot) -> [RepositoryFinding] = { _ in [] },
                evaluate: @escaping @Sendable (RepositoryInspectionContext) async throws -> RepositoryCheckResult) {
        self.id = id; self.title = title; self.category = category; self.symbol = symbol
        self.validityPeriod = validityPeriod
        self.evaluate = evaluate; usesContentCache = true; requiresExtendedInspection = true
        detect = snapshotFindings; availability = { _ in "This detector requires extended inspection." }
        inspect = { context in
            switch try await evaluate(context) {
            case .findings(let findings): return findings
            case .notApplicable(let reason): throw InspectionError.notApplicable(reason)
            case .skipped(let reason): throw InspectionError.skipped(reason)
            case .partial(_, let reason), .unavailable(let reason): throw InspectionError.blocked(reason)
            }
        }
    }

    private static func defaultValidityPeriod(for id: String) -> TimeInterval {
        switch id {
        case "git.staleBranches", "git.oldStashes", "github.description": return 86_400
        case "ci.failing": return 300
        default:
            if id.hasPrefix("git.") || id.hasPrefix("inspection.") { return 300 }
            return 3_600
        }
    }

    public func isDue(result: RepositoryCheckResult?, completedAt: Date?, now: Date = Date()) -> Bool {
        guard let result, let completedAt else { return true }
        let age = now.timeIntervalSince(completedAt)
        let period: TimeInterval
        switch result {
        case .unavailable, .partial: period = min(validityPeriod, 300)
        case .findings, .notApplicable, .skipped: period = validityPeriod
        }
        return age < 0 || age >= period
    }

}

public struct RepositoryIssueCatalog: Sendable {
    /// Git activity is displayed as status, separately from actionable findings.
    public static let synchronizationCheckIDs: Set<String> = ["git.push", "git.pull", "git.diverged", "git.upstream"]
    public static let activityCheckIDs: Set<String> = ["git.changes", "git.push", "git.pull", "git.diverged"]
    public let checks: [RepositoryCheck]

    public init(checks: [RepositoryCheck] = Self.standardChecks) {
        precondition(Set(checks.map(\.id)).count == checks.count, "Check IDs must be unique")
        self.checks = checks
    }

    public func findings(in snapshot: RepositorySnapshot, disabledChecks: Set<String> = []) -> [RepositoryFinding] {
        checks.filter { !disabledChecks.contains($0.id) }.flatMap { $0.detect(snapshot) }
    }

    /// Keep incomplete checks separate from confirmed detector findings.
    public func incompleteItems(in report: RepositoryInspectionReport, disabledChecks: Set<String> = []) -> [RepositoryIssueListItem] {
        let unavailable = report.unavailableChecks
        var covered = Set<String>(), prerequisites: [RepositoryIssueListItem] = []
        for item in report.coverage where item.status == "incomplete" {
            let affected = item.affectedCheckIDs.filter { !disabledChecks.contains($0) && unavailable[$0] != nil && !covered.contains($0) }
            guard !affected.isEmpty, let alias = Self.coverageCompatibilityChecks.first(where: { $0.id == "inspection." + item.id }) else { continue }
            covered.formUnion(affected)
            prerequisites.append(RepositoryIssueListItem(incompleteCheck: alias, repositoryID: report.snapshot.id,
                reason: item.reason + " Affected checks: " + affected.joined(separator: ", ") + "."))
        }
        return prerequisites + checks.compactMap { check in
            guard !disabledChecks.contains(check.id), !covered.contains(check.id), let reason = unavailable[check.id] else { return nil }
            return RepositoryIssueListItem(incompleteCheck: check, repositoryID: report.snapshot.id, reason: reason)
        }
    }

    /// Verification always uses the registered detector, independently of display filters.
    public func verify(_ finding: RepositoryFinding, in snapshot: RepositorySnapshot) -> InspectionVerification {
        guard snapshot.id == finding.repositoryID else { return .unknown("Repository identity changed.") }
        guard let check = checks.first(where: { $0.id == finding.checkID }) else {
            return .unknown("The original detector is no longer registered.")
        }
        if let reason = check.availability(snapshot) { return .unknown(reason) }
        let observed = check.detect(snapshot)
        if case .partial(_, let reason) = RepositoryCheck.result(observed, for: check.id, snapshot: snapshot) {
            return .unknown(reason)
        }
        if let current = observed.first(where: { $0.id == finding.id }) {
            return .present(current.evidence)
        }
        return .absent("Fresh inspection confirms this finding is absent.")
    }

    /// Compatibility selectors; prerequisites are reported as coverage in the default catalog.
    public static let coverageCompatibilityChecks: [RepositoryCheck] = [
        check("inspection.remote", "Remote check failed", .inspection, "exclamationmark.circle") { s in
            guard let error = s.fetchError else { return nil }
            return ("Local status is available; remote counts may be out of date. \(error)", .blocked)
        },
        check("inspection.comparison", "Upstream comparison unavailable", .inspection, "questionmark.circle") { s in
            guard s.upstream != nil, s.ahead == nil || s.behind == nil else { return nil }
            return ("The configured upstream could not be compared with the current branch. Counts are unknown; retry checks to refresh them.", .blocked)
        },
        check("inspection.files", "File checks unavailable", .inspection, "questionmark.circle") { s in
            guard s.rootFiles == nil else { return nil }
            return ("Repository root files could not be inspected. Missing-file checks are unknown.", .blocked)
        }
    ]

    static let requiredRootFilesCheckID = "files.required"

    // Explicit CLI selectors keep their original scope without appearing in the catalog.
    static let rootFileCompatibilityChecks = zip(["files.readme", "files.gitignore", "files.license"], RepositoryCheckPolicy.RequiredFile.defaults)
        .map { id, rule in
            check(id, "Missing \(rule.name)", .setup, "doc.badge.gearshape", inspections: ["files"]) { snapshot in
                snapshot.rootFiles.flatMap { missingFiles(in: $0, rules: [rule]) }
            }
        }

    private static let requiredRootFilesCheck: RepositoryCheck = {
        let title = "Required repository files", symbol = "doc.badge.gearshape"
        let fallback = check(requiredRootFilesCheckID, title, .setup, symbol, inspections: ["files"]) { snapshot in
            snapshot.rootFiles.flatMap { missingFiles(in: $0, rules: RepositoryCheckPolicy.RequiredFile.defaults) }
        }
        return RepositoryCheck(id: requiredRootFilesCheckID, title: title, category: .setup, symbol: symbol,
                               snapshotFindings: fallback.detect, evaluate: { context in
            let policy = try RepositoryCheckPolicy.load(context)
            let files = try CheckSupport.rootFiles(context)
            guard let (evidence, severity) = missingFiles(in: files, rules: policy.requiredFiles) else { return .findings([]) }
            let finding = CheckSupport.finding(context, requiredRootFilesCheckID, "", title, evidence, .setup, symbol, severity: severity)
            return .findings(context.applyingExceptions([finding], policy: policy))
        })
    }()

    private static func missingFiles(in files: [String], rules: [RepositoryCheckPolicy.RequiredFile]) -> (String, IssueSeverity)? {
        let missing = rules.filter { !$0.isPresent(in: files) }
        guard !missing.isEmpty else { return nil }
        let severities = missing.map(\.severity)
        let severity = [IssueSeverity.blocked, .attention, .information].first(where: severities.contains) ?? .information
        return ("Missing at the repository root: \(missing.map(\.name).joined(separator: ", ")).", severity)
    }

    private static let staleBranchesCheck: RepositoryCheck = {
        let fallback = check("git.staleBranches", "Stale branches", .git, "arrow.triangle.branch", inspections: ["branches"]) { snapshot in
            guard !snapshot.staleBranches.isEmpty else { return nil }
            return ("\(snapshot.staleBranches.count) local branches have been inactive for more than \(snapshot.staleBranchAgeDays) days: \(snapshot.staleBranches.joined(separator: ", ")).", .information)
        }
        return RepositoryCheck(id: fallback.id, title: fallback.title, category: fallback.category, symbol: fallback.symbol,
                               snapshotFindings: fallback.detect, evaluate: { context in
            if let reason = fallback.availability(context.snapshot) { throw InspectionError.blocked(reason) }
            _ = try RepositoryCheckPolicy.load(context)
            return .findings(fallback.detect(context.snapshot))
        })
    }()

    public static let standardChecks: [RepositoryCheck] = [
        check("git.changes", "Uncommitted changes", .git, "circle.fill") { s in
            guard !s.changes.isEmpty else { return nil }
            return ("\(s.changedFileCount) files have local changes on \(s.branch).", .information)
        },
        check("git.diverged", "Branch has diverged", .git, "arrow.triangle.branch", inspections: ["comparison"]) { s in
            guard let ahead = s.ahead, let behind = s.behind, ahead > 0, behind > 0 else { return nil }
            return ("\(s.branch) is \(ahead) commits ahead and \(behind) behind \(s.upstream ?? "its upstream"). Review both histories before reconciling them.", .blocked)
        },
        check("git.push", "Commits to push", .git, "arrow.up", inspections: ["comparison"]) { s in
            guard let ahead = s.ahead, let behind = s.behind, ahead > 0, behind == 0 else { return nil }
            return ("\(ahead) commits on \(s.branch) are ahead of \(s.upstream ?? "its upstream").", .attention)
        },
        check("git.pull", "Commits to pull", .git, "arrow.down", inspections: ["comparison"]) { s in
            guard let ahead = s.ahead, let behind = s.behind, behind > 0, ahead == 0 else { return nil }
            return ("\(behind) commits are available from \(s.upstream ?? "its upstream").", .attention)
        },
        staleBranchesCheck,
        check("git.worktrees", "Linked worktrees", .git, "square.on.square", inspections: ["worktrees"]) { s in
            guard !s.worktrees.isEmpty else { return nil }
            return ("\(s.worktrees.count) additional linked worktrees: \(s.worktrees.joined(separator: ", ")).", .information)
        },
        requiredRootFilesCheck,

    ] + RepositoryCIChecks.checks() + RepositoryDependencyChecks.checks() + RepositoryWorkflowChecks.checks()
        + RepositoryHygieneChecks.checks() + RepositoryBrandingChecks.checks() + RepositorySkillChecks.checks() + RepositoryMetadataChecks.checks()
        + RepositoryGitHealthChecks.checks() + RepositoryContentChecks.checks() + RepositoryLockfileChecks.checks()
        + RepositoryRuntimeChecks.checks() + RepositoryWorkflowSecurityChecks.checks() + RepositoryProjectReferenceChecks.checks()
        + RepositoryAccessChecks.checks() + RepositoryDependabotChecks.checks() + RepositorySwiftChecks.checks() + RepositoryActionsPolicyChecks.checks() + RepositoryReleaseAgeChecks.checks() + RepositoryVulnerabilityChecks.checks() + RepositoryWebsiteChecks.checks()
        + RepositoryProductionDeliveryChecks.checks()


    public static func isReadme(_ filename: String) -> Bool {
        let name = filename.lowercased()
        return ["readme", "readme.md", "readme.markdown", "readme.rst", "readme.txt", "readme.adoc"].contains(name)
    }

    public static func isLicense(_ filename: String) -> Bool {
        let stem = filename.lowercased().split(separator: ".").first.map(String.init) ?? ""
        return ["license", "licence", "copying"].contains(stem)
    }

    private static func check(_ id: String, _ title: String, _ category: IssueCategory, _ symbol: String,
                              inspections: [String] = [], evaluate: @escaping @Sendable (RepositorySnapshot) -> (String, IssueSeverity)?) -> RepositoryCheck {
        RepositoryCheck(id: id, title: title, category: category, symbol: symbol, availability: { s in
            for inspection in inspections {
                if let error = s.inspectionErrors[inspection] { return error }
                if inspection == "files", s.rootFiles == nil { return "Repository files could not be inspected." }
                if inspection == "comparison", s.upstream != nil,
                   s.ahead == nil || s.behind == nil { return "Upstream comparison is unavailable." }
            }
            return nil
        }) { snapshot in
            guard let (evidence, severity) = evaluate(snapshot) else { return [] }
            return [RepositoryFinding(repositoryID: snapshot.id, checkID: id, subject: category == .git ? snapshot.branch : "",
                                      title: title, evidence: evidence, category: category, severity: severity,
                                      symbol: symbol)]
        }
    }
}

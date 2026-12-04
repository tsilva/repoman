import Foundation
import XCTest
@testable import RepoManCore

final class RepositoryIssuesTests: XCTestCase {
    private var root: URL!
    private let issues = RepositoryIssueCatalog()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("RepoManIssues-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testIncompleteChecksHaveSeparateCountsWithoutBecomingFindings() throws {
        let snapshot = try GitRepositoryScanner.scan(repository("incomplete"))
        let finding = RepositoryFinding(repositoryID: snapshot.id, checkID: "git.pull", subject: "main",
            title: "Commits to pull", evidence: "3 commits are available.", category: .git, symbol: "arrow.down")
        let ciFinding = RepositoryFinding(repositoryID: snapshot.id, checkID: "ci.coverage",
            title: "Missing CI coverage", evidence: "No validation was found.", category: .ci, symbol: "checkmark.shield")
        let report = RepositoryInspectionReport(snapshot: snapshot, results: [
            "git.pull": .findings([finding]),
            "ci.coverage": .findings([ciFinding]),
            "files.secrets": .unavailable("Tracked text exceeds 1 MiB."),
            "dependencies.lockfileDrift": .unavailable("Python groups need resolver review.")
        ], checkOrder: ["git.pull", "ci.coverage", "files.secrets", "dependencies.lockfileDrift"])
        let incomplete = issues.incompleteItems(in: report)
        XCTAssertTrue(incomplete.allSatisfy(\.isIncomplete))
        XCTAssertEqual(Set(incomplete.map { $0.finding.checkID }), ["files.secrets", "dependencies.lockfileDrift"])
        XCTAssertEqual(incomplete.first { $0.finding.checkID == "dependencies.lockfileDrift" }?.finding.title,
            "Manifest and lockfile consistency")
        XCTAssertEqual(report.findings(), [finding, ciFinding])
        let visible = RepositoryIssueListItem.items(findings: report.findings()) + incomplete
        XCTAssertEqual(RepositoryIssueStatus.counts(in: visible), [.finding: 2, .incomplete: 2])
        XCTAssertEqual(issues.incompleteItems(in: report, disabledChecks: ["files.secrets"]).map { $0.finding.checkID },
            ["dependencies.lockfileDrift"])
        let recovered = RepositoryInspectionReport(snapshot: snapshot, results: [
            "files.secrets": .findings([]), "dependencies.lockfileDrift": .findings([])
        ], checkOrder: ["files.secrets", "dependencies.lockfileDrift"])
        XCTAssertTrue(issues.incompleteItems(in: recovered).isEmpty)
    }

    func testExternallyCorrectedFindingDisappearsAfterRefresh() throws {
        let repo = try repository("external-fix", initialFiles: ["README.md", ".gitignore"])
        let initial = issues.findings(in: try GitRepositoryScanner.scan(repo))
        let finding = try XCTUnwrap(initial.first { $0.checkID == "files.required" })
        XCTAssertEqual(finding.evidence, "Missing at the repository root: LICENSE.")
        XCTAssertEqual(finding.severity, .information)
        try write("LICENSE", "Example license", in: repo)
        let current = issues.findings(in: try GitRepositoryScanner.scan(repo))
        XCTAssertFalse(current.contains { $0.checkID == "files.required" })
    }

    func testFlatIssueOrderingKeepsEveryInstanceInCategoryAndCheckOrder() {
        func finding(_ checkID: String, _ category: IssueCategory, _ subject: String) -> RepositoryFinding {
            RepositoryFinding(repositoryID: "/example/repo", checkID: checkID, subject: subject,
                title: checkID, evidence: subject, category: category, symbol: "doc")
        }
        let stashA = finding("git.oldStashes", .git, "first")
        let stashB = finding("git.oldStashes", .git, "second")
        let branches = finding("git.staleBranches", .git, "main")
        let docs = finding("docs.example", .documentation, "README.md")
        let ci = finding("ci.example", .ci, "build")
        let checks = [RepositoryCheck(id: "git.staleBranches", title: "Branches", category: .git, symbol: "doc", detect: { _ in [] }),
                      RepositoryCheck(id: "git.oldStashes", title: "Stashes", category: .git, symbol: "doc", detect: { _ in [] })]
        let input = RepositoryIssueListItem.items(findings: [ci, stashA, docs, branches, stashB])
        let ordered = RepositoryIssueListItem.sortedByCheckCategory(input, checks: checks)
        XCTAssertEqual(ordered.map(\.finding.id), [branches.id, stashA.id, stashB.id, docs.id, ci.id])
        XCTAssertEqual(Set(ordered.map(\.id)), Set(input.map(\.id)))
    }

    func testIncompleteChecksRetainIdentityAndCategoryInFlatOrdering() {
        let check = RepositoryCheck(id: "git.unknown", title: "Unknown", category: .git, symbol: "questionmark", detect: { _ in [] })
        let incomplete = RepositoryIssueListItem(incompleteCheck: check, repositoryID: "/example/repo", reason: "Unavailable")
        let finding = RepositoryFinding(repositoryID: "/example/repo", checkID: "docs.example", title: "Docs",
            evidence: "Missing", category: .documentation, symbol: "doc")
        let ordered = RepositoryIssueListItem.sortedByCheckCategory([RepositoryIssueListItem(finding: finding), incomplete], checks: [check])
        XCTAssertEqual(ordered.first?.id, incomplete.id)
        XCTAssertEqual(ordered.first?.incompleteReason, "Unavailable")
        XCTAssertEqual(RepositoryIssueStatus.counts(in: ordered), [.finding: 1, .incomplete: 1])
    }

    func testRequiredFilesRecognizeVariantsAndDoNotTreatUnknownAsMissing() throws {
        let repo = try repository("files")
        try write("ReadMe.rst", "Docs", in: repo)
        try write("LICENCE.txt", "Terms", in: repo)
        try write(".gitignore", "ignored/", in: repo)
        let snapshot = try GitRepositoryScanner.scan(repo)
        XCTAssertFalse(issues.findings(in: snapshot).contains { $0.checkID.hasPrefix("files.") })
        let unknown = RepositorySnapshot(url: repo, name: "files", branch: "main", upstream: nil, remoteURL: nil,
                                         ahead: nil, behind: nil, changes: [], staleBranches: [], worktrees: [], commits: [])
        XCTAssertTrue(issues.findings(in: unknown).isEmpty)
        let check = try XCTUnwrap(issues.checks.first { $0.id == "files.required" })
        XCTAssertNotNil(check.availability(unknown))
        XCTAssertFalse(issues.checks.contains { $0.id.hasPrefix("inspection.") })
    }

    func testSharedManifestMergesObjectsAndKeepsExceptionsLocal() throws {
        let repo = try repository("shared-policy", initialFiles: ["README.md"])
        try write(".repoman.json", #"{"notebooks":{"enabled":false},"ci":{"expectedChecks":[]},"requiredFiles":[]}"#, in: repo)
        let shared = #"{"notebooks":{"enabled":true,"maximumOutputBytes":4096},"ci":{"components":[{"path":"."}],"expectedChecks":[{"name":"test"}]},"exceptions":{"example":{"file":"Shared reason"}},"requiredFiles":[{"name":"NOTICE","names":["NOTICE"]}]}"#
        var context = RepositoryInspectionContext(snapshot: try GitRepositoryScanner.scan(repo))
        context.ownerPolicy = try OwnerCheckPolicy.validated(Data(shared.utf8), source: "fixture/.github")
        let policy = try RepositoryCheckPolicy.load(context)
        XCTAssertEqual(policy.notebooks.enabled, false)
        XCTAssertEqual(policy.notebooks.maximumOutputBytes, 4096)
        XCTAssertEqual(policy.ci.components?.map(\.path), ["."])
        XCTAssertTrue(policy.ci.expectedChecks.isEmpty)
        XCTAssertTrue(policy.exceptions.isEmpty)
        XCTAssertTrue(policy.requiredFiles.isEmpty)
    }

    func testSharedThresholdsAndTelemetryDefaultsMergeWithLocalSettings() throws {
        let repo = try repository("policy-defaults")
        let shared = #"{"stashAgeDays":45,"maximumTrackedFileBytes":20971520,"websitePolicy":{"telemetryDefaults":{"ga4":"optional","sentry":"disabled"}}}"#
        var context = RepositoryInspectionContext(snapshot: try GitRepositoryScanner.scan(repo))
        context.ownerPolicy = try OwnerCheckPolicy.validated(Data(shared.utf8), source: "fixture/.github")
        XCTAssertEqual(try RepositoryCheckPolicy.load(context).stashAgeDays, 45)
        try write(".repoman.json", #"{"stashAgeDays":60,"websitePolicy":{"telemetryDefaults":{"ga4":"required"}}}"#, in: repo)
        var local = RepositoryInspectionContext(snapshot: try GitRepositoryScanner.scan(repo))
        local.ownerPolicy = context.ownerPolicy
        let policy = try RepositoryCheckPolicy.load(local)
        XCTAssertEqual(policy.stashAgeDays, 60)
        XCTAssertEqual(policy.maximumTrackedFileBytes, 20_971_520)
        XCTAssertEqual(policy.websitePolicy.telemetryDefault(for: "ga4").expectation, .required)
        XCTAssertEqual(policy.websitePolicy.telemetryDefault(for: "sentry").expectation, .disabled)
    }

    func testPublishedSharedManifestUsesOnlyRegularFileAtVerifiedDefaultBranchCommit() throws {
        let sha = String(repeating: "a", count: 40)
        let manifest = #"{"requiredFiles":[]}"#
        let tree = #"{"data":{"repository":{"nameWithOwner":"fixture/.github","isArchived":false,"defaultBranchRef":{"target":{"oid":"\#(sha)","tree":{"entries":[{"name":".repoman.json","mode":33188}]}}}}}}"#
        let blob = #"{"data":{"repository":{"object":{"text":"{\"requiredFiles\":[]}","byteSize":\#(manifest.utf8.count),"isBinary":false}}}}"#
        var requests = [[String]]()
        let result = try OwnerCheckPolicy.published(owner: "fixture") { arguments in
            try GitHubVault.validate(arguments)
            requests.append(arguments)
            return Data((requests.count == 1 ? tree : blob).utf8)
        }
        XCTAssertEqual(result.data, Data(manifest.utf8))
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests[1].contains("ref=\(sha):.repoman.json"))
        let wrongPath = requests[1].map { $0.replacingOccurrences(of: ":.repoman.json", with: ":other.json") }
        XCTAssertThrowsError(try GitHubVault.validate(wrongPath))
        XCTAssertThrowsError(try OwnerCheckPolicy.published(owner: "fixture") { _ in
            Data(tree.replacingOccurrences(of: "33188", with: "40960").utf8)
        })
    }

    func testDivergenceProducesOneFindingAndWorktreesAreInformational() {
        let snapshot = RepositorySnapshot(url: root, name: "repo", branch: "feature", upstream: "origin/feature", remoteURL: nil,
                                           ahead: 2, behind: 3, changes: [], staleBranches: ["old"], worktrees: ["linked"], commits: [],
                                           rootFiles: ["README.md", ".gitignore", "LICENSE"])
        XCTAssertEqual(issues.findings(in: snapshot).map(\.checkID), ["git.diverged", "git.staleBranches", "git.worktrees"])
        let informational = issues.findings(in: snapshot, disabledChecks: ["git.diverged"])
        XCTAssertEqual(informational.count, 2)
        XCTAssertTrue(informational.allSatisfy { $0.severity == .information })
        XCTAssertTrue(informational[0].evidence.contains("old"))
        XCTAssertTrue(informational[1].evidence.contains("linked"))
    }

    func testDirectoriesNamedLikeDocumentsDoNotSatisfyFileChecks() throws {
        let repo = try repository("directories")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("README.md"), withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".gitignore"), withIntermediateDirectories: false)
        let findings = issues.findings(in: try GitRepositoryScanner.scan(repo)).filter { $0.checkID == "files.required" }
        XCTAssertEqual(findings.map(\.evidence), ["Missing at the repository root: README, .gitignore, LICENSE."])
        XCTAssertEqual(findings.map(\.severity), [.attention])
    }

    func testUnknownUpstreamCountsRemainVisibleAsUnknown() {
        let snapshot = RepositorySnapshot(url: root, name: "unknown", branch: "main", upstream: "origin/main", remoteURL: nil,
                                          ahead: nil, behind: nil, changes: [], staleBranches: [], worktrees: [], commits: [],
                                          rootFiles: ["README.md", ".gitignore", "LICENSE"])
        XCTAssertTrue(issues.findings(in: snapshot).isEmpty)
        let legacy = RepositoryIssueCatalog(checks: RepositoryIssueCatalog.coverageCompatibilityChecks)
        XCTAssertEqual(legacy.findings(in: snapshot).map(\.checkID), ["inspection.comparison"])
    }

    func testCustomDetectorUsesStableIdentityAndCanReturnMultipleSubjects() throws {
        let repo = try repository("custom")
        let check = RepositoryCheck(id: "custom.check", title: "Custom", category: .setup, symbol: "doc") { s in
            ["a", "b"].map { RepositoryFinding(repositoryID: s.id, checkID: "custom.check", subject: $0,
                                               title: "Custom finding", evidence: "Evidence", category: .setup, symbol: "doc") }
        }
        let catalog = RepositoryIssueCatalog(checks: [check])
        let first = catalog.findings(in: try GitRepositoryScanner.scan(repo))
        let second = catalog.findings(in: try GitRepositoryScanner.scan(repo))
        XCTAssertEqual(first.map(\.id), second.map(\.id))
        XCTAssertEqual(Set(first.map(\.id)).count, 2)
    }

    func testInspectionReportsProgressAndFindingsBeforeSlowChecksFinish() async {
        let snapshot = RepositorySnapshot(url: root, name: "progress", branch: "main", upstream: nil, remoteURL: nil,
                                          ahead: nil, behind: nil, changes: [], staleBranches: [], worktrees: [], commits: [])
        let gate = InspectionTestGate()
        // Unblock on failure too, so a scheduler regression fails instead of hanging the suite.
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(2)); await gate.open() } catch {}
        }
        defer { watchdog.cancel() }
        let recorder = InspectionProgressRecorder()
        let catalog = RepositoryIssueCatalog(checks: [
            RepositoryCheck(id: "fast", title: "Fast", category: .setup, symbol: "doc", inspect: { context in
                [RepositoryFinding(repositoryID: context.snapshot.id, checkID: "fast", title: "Found early",
                                   evidence: "Evidence", category: .setup, symbol: "doc")]
            }),
            RepositoryCheck(id: "slow", title: "Slow", category: .setup, symbol: "doc", inspect: { _ in
                await gate.wait()
                return []
            }),
            RepositoryCheck(id: "unavailable", title: "Unavailable", category: .setup, symbol: "doc", inspect: { _ in
                throw GitError.failed("Unavailable")
            }),
            RepositoryCheck(id: "empty", title: "Empty", category: .setup, symbol: "doc", detect: { _ in [] }),
            RepositoryCheck(id: "next-batch", title: "Next batch", category: .setup, symbol: "doc", detect: { _ in [] })
        ])
        let final = await catalog.inspect(snapshot, onProgress: { report in
            await recorder.append(report)
            if report.results["next-batch"] != nil { await gate.open() }
        })
        let reports = await recorder.reports
        XCTAssertEqual(reports.map { $0.results.count }, Array(0...5))
        XCTAssertTrue(reports.allSatisfy { $0.checkOrder.count == 5 })
        XCTAssertTrue(reports.contains { !$0.findings().isEmpty && $0.results["slow"] == nil })
        XCTAssertTrue(reports.contains { $0.results["next-batch"] != nil && $0.results["slow"] == nil })
        XCTAssertEqual(final.unavailableChecks["unavailable"], "Unavailable")
        XCTAssertEqual(final.findings().map(\.title), ["Found early"])
        XCTAssertEqual(reports.last?.results.count, final.results.count)
    }

    func testEmptyInspectionReportsZeroChecks() async {
        let snapshot = RepositorySnapshot(url: root, name: "empty", branch: "main", upstream: nil, remoteURL: nil,
                                          ahead: nil, behind: nil, changes: [], staleBranches: [], worktrees: [], commits: [])
        let recorder = InspectionProgressRecorder()
        let report = await RepositoryIssueCatalog(checks: []).inspect(snapshot, onProgress: { await recorder.append($0) })
        let reports = await recorder.reports
        XCTAssertEqual(reports.count, 1)
        XCTAssertTrue(report.results.isEmpty)
        XCTAssertTrue(report.checkOrder.isEmpty)
    }

    private func repository(_ name: String, initialFiles: [String] = []) throws -> URL {
        let repo = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-b", "main"], at: repo)
        try configure(repo)
        if !initialFiles.isEmpty {
            for file in initialFiles { try write(file, "initial\n", in: repo) }
            try git(["add", "."], at: repo)
            try git(["commit", "-m", "Initial"], at: repo)
        }
        return repo
    }

    private func configure(_ repo: URL) throws {
        try git(["config", "user.name", "RepoMan Test"], at: repo)
        try git(["config", "user.email", "repoman@example.invalid"], at: repo)
        try git(["config", "commit.gpgsign", "false"], at: repo)
        try git(["config", "core.hooksPath", "/dev/null"], at: repo)
    }

    private func remoteRepositories() throws -> (URL, URL) {
        let remote = root.appendingPathComponent("origin.git")
        try git(["init", "--bare", remote.path], at: root)
        let repo = try repository("repo", initialFiles: ["a.txt"])
        try git(["remote", "add", "origin", remote.path], at: repo)
        try git(["push", "-u", "origin", "main"], at: repo)
        let other = root.appendingPathComponent("other")
        try git(["clone", "-b", "main", remote.path, other.path], at: root)
        try configure(other)
        return (repo, other)
    }

    private func write(_ path: String, _ text: String, in repo: URL) throws {
        try text.write(to: repo.appendingPathComponent(path), atomically: true, encoding: .utf8)
    }
    func testSynchronizationSummaryNeverTreatsStaleCountsAsFreshAlignment() {
        var snapshot = RepositorySnapshot(url: root, name: "repo", branch: "main", upstream: "origin/main", remoteURL: "https://github.com/example/project.git", ahead: 0, behind: 0, changes: [], staleBranches: [], worktrees: [], commits: [])
        XCTAssertTrue(snapshot.synchronizationIsProvisional)
        XCTAssertTrue(snapshot.synchronizationSummary.contains("freshness is unknown"))
        snapshot.fetchedAt = Date()
        XCTAssertFalse(snapshot.synchronizationIsProvisional)
        XCTAssertEqual(snapshot.synchronizationSummary, "main matches origin/main.")
        snapshot.fetchError = "Refresh failed"
        XCTAssertTrue(snapshot.synchronizationIsProvisional)
        XCTAssertTrue(snapshot.synchronizationSummary.contains("freshness is unknown"))
        XCTAssertEqual(RepositoryIssueCatalog.synchronizationCheckIDs, ["git.push", "git.pull", "git.diverged", "git.upstream"])
    }

    private func git(_ arguments: [String], at repo: URL) throws { _ = try GitRunner.run(arguments, at: repo) }
    private func text(_ arguments: [String], at repo: URL) throws -> String { try GitRunner.text(arguments, at: repo) }
}

private actor InspectionProgressRecorder {
    var reports: [RepositoryInspectionReport] = []
    func append(_ report: RepositoryInspectionReport) { reports.append(report) }
}

private actor InspectionTestGate {
    private var isOpen = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }


}

import Foundation

enum RepositoryHygieneChecks {
    static func checks() -> [RepositoryCheck] {
        [
            RepositoryCheck(id: "files.generatedTracked", title: "Generated and ignored files", category: .setup,
                symbol: "trash.slash", evaluate: generatedAndIgnoredFiles),
            CheckSupport.check("git.oldStashes", "Old stashes", .git, "archivebox", inspect: { context, policy in
                let output = try context.gitRead(["stash", "list", "--format=%H%x09%ct"])
                let lines = String(decoding: output, as: UTF8.self).split(separator: "\n")
                guard lines.count <= 100 else { throw InspectionError.blocked("More than 100 stashes need review.") }
                var findings: [RepositoryFinding] = []
                for line in lines {
                    let parts = line.split(separator: "\t")
                    guard parts.count == 2, CheckSupport.matches(String(parts[0]), #"^[a-f0-9]{40,64}$"#), let timestamp = TimeInterval(parts[1]), timestamp.isFinite, (0...4_102_444_800).contains(timestamp) else { throw InspectionError.blocked("Git returned invalid stash metadata.") }
                    let date = Date(timeIntervalSince1970: timestamp)
                    let days = Int(context.snapshot.checkedAt.timeIntervalSince(date) / 86_400)
                    guard days >= policy.stashAgeDays else { continue }
                    let sha = String(parts[0])
                    guard findings.count < 20 else { throw InspectionError.blocked("More than 20 old stashes need review.") }
                    let paths = String(decoding: try context.gitRead(["stash", "show", "--no-ext-diff", "--no-textconv", "--include-untracked", "--name-only", "-z", sha]), as: UTF8.self).split(separator: "\0").prefix(10).joined(separator: ", ")
                    findings.append(CheckSupport.finding(context, "git.oldStashes", sha, "Old stash", "Stash \(sha.prefix(8)) is \(days) days old (threshold: \(policy.stashAgeDays)). Files: \(paths.isEmpty ? "none listed" : paths). Review it before restoring or deleting anything.", .git, "archivebox", severity: .information))
                }
                return findings
            }),
            CheckSupport.check("git.unfinishedOperation", "Git operation unfinished", .git, "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90", inspect: { context, _ in
                var findings: [RepositoryFinding] = []
                let unmerged = try context.gitRead(["ls-files", "--unmerged", "-z"])
                if !unmerged.isEmpty { findings.append(CheckSupport.finding(context, "git.unfinishedOperation", "conflicts", "Unmerged files", "The index contains unresolved merge entries. Preserve both sides while reviewing conflicts.", .git, "exclamationmark.triangle", severity: .blocked)) }
                let operations = [("MERGE_HEAD", "merge"), ("rebase-merge", "rebase"), ("rebase-apply", "rebase or am"),
                                  ("CHERRY_PICK_HEAD", "cherry-pick"), ("REVERT_HEAD", "revert"), ("sequencer", "sequencer")]
                let arguments = operations.flatMap { marker, _ in ["--git-path", marker] }
                let output = try context.gitRead(["rev-parse"] + arguments)
                let paths = String(decoding: output, as: UTF8.self).split(separator: "\n")
                for (index, operation) in operations.enumerated() {
                    let (marker, name) = operation
                    // If a Git directory has a newline in its name, resolve each path separately.
                    let resolved = paths.count == operations.count ? String(paths[index])
                        : String(decoding: try context.gitRead(["rev-parse", "--git-path", marker]), as: UTF8.self)
                    let path = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !path.isEmpty else { throw InspectionError.blocked("Git returned an empty operation marker path.") }
                    let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : context.snapshot.url.appendingPathComponent(path)
                    do {
                        _ = try url.resourceValues(forKeys: [.isDirectoryKey])
                        findings.append(CheckSupport.finding(context, "git.unfinishedOperation", marker, "Git operation unfinished", "Git metadata indicates an unfinished \(name). Review progress before continuing or aborting it.", .git, "exclamationmark.triangle", severity: .blocked))
                    } catch let error as CocoaError where error.code == .fileReadNoSuchFile { continue }
                }
                let branch = try context.gitRead(["symbolic-ref", "--quiet", "--short", "HEAD"], successfulExitCodes: [0, 1])
                if branch.isEmpty { findings.append(CheckSupport.finding(context, "git.unfinishedOperation", "HEAD", "Detached HEAD", "HEAD is detached. Inspect commits and choose how to preserve them before changing branches.", .git, "arrow.triangle.branch", severity: .information)) }
                return findings
            }),
            CheckSupport.fileCheck("docs.brokenLinks", "Broken local documentation links", .documentation, "link", paths: { try documentationPaths($0) }, evaluate: { context, _, path in
                try documentationFindings(context, path: path)
            }),
            CheckSupport.check("notebooks.hygiene", "Notebook hygiene", .documentation, "book.closed", inspect: { context, policy in
                guard policy.notebooks.enabled else { throw InspectionError.skipped("Notebook hygiene is disabled (notebooks.enabled defaults to false; set it to true to enable this check).") }
                let paths = try context.trackedPaths(matching: [":(glob)**/*.ipynb"])
                guard !paths.isEmpty else { throw InspectionError.notApplicable("No tracked notebooks were found.") }
                guard paths.count <= 250 else { throw InspectionError.blocked("More than 250 notebooks need inspection.") }
                var findings: [RepositoryFinding] = [], totalBytes = 0
                for path in paths {
                    let text = try context.readNotebook(path)
                    totalBytes += text.utf8.count
                    guard totalBytes <= 33_554_432 else { throw InspectionError.blocked("Notebook inspection exceeds the 32 MiB repository limit.") }
                    guard let notebook = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                          (notebook["nbformat"] as? Int) == 4, let cells = notebook["cells"] as? [[String: Any]] else {
                        throw InspectionError.blocked("Unsupported notebook format in " + path)
                    }
                    var outputBytes = 0, errors = 0
                    for cell in cells where (cell["cell_type"] as? String) == "code" {
                        guard let outputs = cell["outputs"] as? [[String: Any]] else { throw InspectionError.blocked("Invalid notebook outputs in " + path) }
                        outputBytes += try JSONSerialization.data(withJSONObject: outputs).count
                        errors += outputs.filter { ($0["output_type"] as? String) == "error" }.count
                    }
                    if errors > 0 || outputBytes > policy.notebooks.maximumOutputBytes {
                        findings.append(CheckSupport.finding(context, "notebooks.hygiene", path, "Notebook hygiene", "\(path) has \(errors) saved error outputs and \(outputBytes) bytes of serialized outputs (limit: \(policy.notebooks.maximumOutputBytes)). Preserve intentional teaching examples or record an exception.", .documentation, "book.closed", severity: .information))
                    }
                }
                return findings
            })
        ]
    }

    private static func generatedAndIgnoredFiles(_ context: RepositoryInspectionContext) throws -> RepositoryCheckResult {
        let policy = try RepositoryCheckPolicy.load(context)
        let directories = ["node_modules", "__pycache__", ".venv", "DerivedData", ".DS_Store", ".pytest_cache", ".mypy_cache", ".build", ".next", ".ruff_cache"]
        let custom = policy.generatedFilePaths
        let patterns = directories.flatMap { [":(glob)**/" + $0, ":(glob)**/" + $0 + "/**"] }
            + [":(glob)**/*.pyc", ":(glob)**/*.pyo"] + custom.map { ":(literal)" + $0 }
        var evidence: [String: String] = [:]
        var gaps: [String] = []

        do {
            for path in try context.unignoredUntrackedPaths(matching: patterns) {
                evidence[path] = "\(path) is a generated path that is missing an effective .gitignore rule."
            }
        } catch { gaps.append("Could not list untracked generated paths missing .gitignore coverage.") }
        do {
            for path in try context.trackedPaths(matching: patterns) {
                evidence[path] = "Git tracks the generated path \(path). Keep generated paths out of the index and cover them with .gitignore."
            }
        } catch { gaps.append("Could not list tracked generated paths.") }
        do {
            for path in try context.trackedPathsIgnoredByGitignore() {
                evidence[path] = "Git tracks \(path) even though it matches a repository .gitignore rule."
            }
        } catch { gaps.append("Could not list tracked paths matching repository .gitignore rules.") }

        let candidates = evidence.sorted { $0.key < $1.key }.map { path, detail in
            CheckSupport.finding(context, "files.generatedTracked", path, "Generated and ignored files", detail,
                .setup, "trash.slash", severity: .blocked)
        }
        let findings = context.applyingExceptions(candidates, policy: policy)
        return gaps.isEmpty ? .findings(findings) : .partial(findings, gaps.joined(separator: "\n"))
    }

    private static func documentationPaths(_ context: RepositoryInspectionContext) throws -> [String] {
        let root = try CheckSupport.rootFiles(context)
        let paths = Set(root.filter { RepositoryIssueCatalog.isReadme($0) || $0 == "AGENTS.md" } + (try context.trackedPaths(matching: [":(glob)**/SKILL.md", ":(glob)docs/**/*.md"])).filter {
            $0.hasSuffix("SKILL.md") || $0 == "docs/README.md" || ($0.hasPrefix("docs/") && $0.hasSuffix(".md"))
        }).sorted()
        guard paths.count <= 100 else { throw InspectionError.blocked("More than 100 documentation files need inspection.") }
        return paths
    }
    private static func documentationFindings(_ context: RepositoryInspectionContext, path: String) throws -> RepositoryCheckResult {
        var findings: [RepositoryFinding] = []
        let text = markdownProse(try context.readText(path))
        let links = text.replacingOccurrences(of: #"`[^`\n]*`"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?s)<!--.*?-->"#, with: "", options: .regularExpression)
        var targets = CheckSupport.captures(links, #"\]\(\s*(<[^>]+>|[^\s)]+)(?:\s+[^)]*)?\)"#).map { $0[1] }
        targets += CheckSupport.captures(links, #"(?m)^\s*\[[^\]]+\]:\s*(<[^>]+>|\S+)"#).map { $0[1] }
        targets += CheckSupport.captures(links, #"(?i)(?:src|href)\s*=\s*["']([^"']+)["']"#).map { $0[1] }
        if (path as NSString).lastPathComponent == "AGENTS.md" {
            targets += CheckSupport.captures(text, #"`((?:\./)?(?:\.agents|\.codex)/[^`\n]+/SKILL\.md)`"#)
                .map { $0[1] }.filter { !$0.contains("*") }
        }
        var missing: [String] = [], reasons: [String] = []
        var failedTargets = 0
        for raw in Set(targets).sorted() {
            let target = raw.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            guard !target.isEmpty, !target.hasPrefix("#"), !target.hasPrefix("/"), !target.hasPrefix("//"),
                  !CheckSupport.matches(target, #"^[a-zA-Z][a-zA-Z0-9+.-]*:"#), !target.contains("${"), !target.contains("{{") else { continue }
            let file = target.components(separatedBy: CharacterSet(charactersIn: "?#"))[0]
            guard let decoded = file.removingPercentEncoding, !decoded.isEmpty else {
                failedTargets += 1
                if reasons.count < 5 { reasons.append("Invalid local link encoding in " + path) }
                continue
            }
            let directory = (path as NSString).deletingLastPathComponent
            let relative = directory.isEmpty ? decoded : directory + "/" + decoded
            do { if !(try context.localTargetExists(relative)) { missing.append(target) } }
            catch {
                failedTargets += 1
                if reasons.count < 5 { reasons.append(error.localizedDescription) }
            }
        }
        if !missing.isEmpty { findings.append(CheckSupport.finding(context, "docs.brokenLinks", path, "Broken local documentation links", "\(path) references missing local targets: \(missing.joined(separator: ", ")). Fenced code samples and external URLs are skipped.", .documentation, "link")) }
        guard failedTargets > 0 else { return .findings(findings) }
        let remainder = failedTargets > reasons.count ? "\n\(failedTargets - reasons.count) additional targets could not be inspected." : ""
        return .partial(findings, path + ": " + reasons.joined(separator: "\n") + remainder)
    }
    static func markdownProse(_ source: String) -> String {
        var fence: String?, result: [String] = []
        for raw in source.components(separatedBy: .newlines) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let marker = String(trimmed.prefix(3))
                if fence == marker { fence = nil } else if fence == nil { fence = marker }
                continue
            }
            guard fence == nil, !raw.hasPrefix("    "), !raw.hasPrefix("\t") else { continue }
            result.append(raw)
        }
        return result.joined(separator: "\n")
    }
}

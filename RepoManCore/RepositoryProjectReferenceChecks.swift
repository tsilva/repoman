import Foundation

enum RepositoryProjectReferenceChecks {
    static func checks() -> [RepositoryCheck] {
        [RepositoryCheck(id: "files.projectReferences", title: "Broken project references", category: .setup, symbol: "link.badge.plus", evaluate: { context in
            let policy = try RepositoryCheckPolicy.load(context)
            var evidence: [String: Set<String>] = [:]
            var reasons = Set<String>()
            func missing(_ subject: String, _ path: String, generated: Bool = false, dependencyRoot: String? = nil) throws {
                guard !path.contains("$") && !path.contains("~") else { throw InspectionError.blocked("Dynamic project paths need manual review.") }
                if let dependencyRoot {
                    if try context.localTargetExists(path) { return }
                    if !(try context.localTargetExists(dependencyRoot + "/package.json")) {
                        reasons.insert(subject + ": Cannot verify dependency-provided target " + path + "; install the locked dependencies before checking its contents.")
                        return
                    }
                    // An installed package with a missing referenced file is still a real broken target.
                    evidence[subject, default: []].insert("Installed dependency target \(path) is missing.")
                    return
                }
                if generated {
                    let components = path.split(separator: "/")
                    if components.contains(where: { ["dist", "build", "out", ".next", "target"].contains(String($0)) }) { return }
                    // Ignore rules distinguish build entry points from missing tracked source.
                    if !(try context.gitRead(["check-ignore", "--no-index", "--", path], successfulExitCodes: [0, 1])).isEmpty { return }
                }
                if path.contains("*") {
                    let matches = try expand(path, context: context)
                    if matches.isEmpty { evidence[subject, default: []].insert("No local target matches \(path).") }
                } else if !(try context.localTargetExists(path)) {
                    evidence[subject, default: []].insert("Local target \(path) is missing.")
                }
            }
            for manifest in try CheckSupport.manifests(context) where !manifest.hasSuffix("requirements.txt") {
                let directory = (manifest as NSString).deletingLastPathComponent
                func beside(_ path: String) -> String { directory.isEmpty ? path : directory + "/" + path }
                if manifest.hasSuffix("package.json") {
                    let json = try RepositoryLockfileChecks.json(context, manifest)
                    let dependencies = Set(["dependencies", "devDependencies", "optionalDependencies"].flatMap { field in
                        (json[field] as? [String: Any] ?? [:]).compactMap { name, raw -> String? in
                            guard let value = raw as? String, !value.isEmpty else { return nil }
                            return name
                        }
                    })
                    func dependencyRoot(_ target: String) -> String? {
                        let parts = target.split(separator: "/").map(String.init).filter { $0 != "." }
                        guard !parts.contains(".."), parts.first == "node_modules", parts.count >= 3 else { return nil }
                        let scoped = parts[1].hasPrefix("@")
                        guard !scoped || parts.count >= 4 else { return nil }
                        let name = scoped ? parts[1] + "/" + parts[2] : parts[1]
                        guard CheckSupport.matches(name, #"^(?:@[A-Za-z0-9._-]+/)?[A-Za-z0-9_-][A-Za-z0-9._-]*$"#), dependencies.contains(name) else { return nil }
                        return beside("node_modules/" + name)
                    }
                    var patterns: [String] = []
                    if let workspace = json["workspaces"] {
                        guard let list = workspace as? [String] ?? (workspace as? [String: Any])?["packages"] as? [String] else {
                            throw InspectionError.blocked("Unsupported workspace member syntax.")
                        }
                        patterns = list
                    }
                    let pnpm = beside("pnpm-workspace.yaml")
                    if try context.exists(pnpm) {
                        let raw = try context.yaml(pnpm).values["packages"]
                        if let raw { patterns += try stringArray(raw, yaml: true) }
                    }
                    try workspace(patterns, excludes: [], manifest: manifest, directory: directory, filename: "package.json", context: context, evidence: &evidence)
                    for field in ["main", "module", "types", "typings", "bin", "exports"] {
                        for target in try targets(json[field]) {
                            if field == "exports" && !target.hasPrefix("./") { continue }
                            // Expo's private-app main is a framework module specifier, not a local filename.
                            // Ordinary package main/module/types/bin/exports fields retain local-path semantics.
                            if field == "main", target == "expo-router/entry", json["private"] as? Bool == true,
                               dependencies.contains("expo"), dependencies.contains("expo-router") {
                                try missing(manifest, beside("node_modules/expo-router/entry.js"), dependencyRoot: beside("node_modules/expo-router"))
                            } else {
                                try missing(manifest, beside(target), generated: true,
                                            dependencyRoot: field == "main" ? dependencyRoot(target) : nil)
                            }
                        }
                    }
                    if let scripts = json["scripts"] as? [String: String] {
                        for command in scripts.values { for path in try scriptPaths(command) { try missing(manifest, beside(path), dependencyRoot: dependencyRoot(path)) } }
                    }
                } else {
                    let values = try context.toml(manifest, allSections: true).values
                    let members = try stringArray(values["tool.uv.workspace.members"] ?? "[]")
                    let excluded = try stringArray(values["tool.uv.workspace.exclude"] ?? "[]")
                    try workspace(members, excludes: excluded, manifest: manifest, directory: directory, filename: "pyproject.toml", context: context, evidence: &evidence)
                }
            }
            for (path, _) in try CheckSupport.workflows(context) {
                let events = WorkflowInspection.events(try context.workflowLines(path))
                let allowsRunRef = events.contains("workflow_run") && events.isSubset(of: ["workflow_run", "workflow_dispatch"])
                // Reusable workflow paths are repository-relative, independent of runner checkout paths.
                for reference in try context.workflowReferences(path) where reference.hasPrefix("./") && (reference.hasSuffix(".yml") || reference.hasSuffix(".yaml")) {
                    try missing(path, reference)
                }
                var job = "", layouts: [String: Bool] = [:], dynamicLayout = false
                func resolve(_ target: String) throws -> String? {
                    let normalized = try checkoutPath(target)
                    if dynamicLayout {
                        reasons.insert(path + ": Dynamic checkout paths need manual reference review.")
                        return nil
                    }
                    if let prefix = layouts.keys.sorted(by: { $0.count > $1.count }).first(where: { $0 == "." || normalized == $0 || normalized.hasPrefix($0 + "/") }) {
                        guard layouts[prefix] == true else {
                            reasons.insert(path + ": Checkout repository, revision, sparse contents or step condition cannot be verified from local files.")
                            return nil
                        }
                        if prefix == "." { return normalized }
                        return normalized == prefix ? "." : String(normalized.dropFirst(prefix.count + 1))
                    }
                    guard layouts.isEmpty else {
                        reasons.insert(path + ": Reference falls outside the job's checkout paths; generated workspace files need manual review.")
                        return nil
                    }
                    return normalized
                }
                for step in try context.workflowSteps(path, includeInputs: true, inputKeys: ["node-version-file", "python-version-file"], checkoutInputKeys: ["path", "repository", "ref", "sparse-checkout"]) {
                    if step.job != job { job = step.job; layouts = [:]; dynamicLayout = false }
                    if step.uses?.lowercased().hasPrefix("actions/checkout@") == true {
                        if let prefix = try? checkoutPath(step.inputs["path"] ?? ".") {
                            let remote = GitHubCI.repository(context.snapshot.remoteURL)
                            let expected = remote.map { ($0.owner + "/" + $0.name).lowercased() }
                            let ref = step.inputs["ref"]
                            // The job's condition applies to checkout and its consumers alike.
                            // Event commit selectors are checked against the local tree for this static path check.
                            layouts[prefix] = !step.stepConditional &&
                                WorkflowInspection.isSameRepositoryCheckout(step, repository: expected) &&
                                (WorkflowInspection.isCurrentWorkflowRef(ref) || (allowsRunRef && isWorkflowRunRef(ref)))
                        } else { dynamicLayout = true }
                    }
                    if let reference = step.uses, reference.hasPrefix("./"), !reference.hasSuffix(".yml"), !reference.hasSuffix(".yaml"), let local = try resolve(reference) {
                        if try !context.exists(local + "/action.yml") && !context.exists(local + "/action.yaml") {
                            evidence[path, default: []].insert("Local action \(reference) has no action.yml or action.yaml.")
                        }
                    }
                    let directory = step.workingDirectory ?? "."
                    if directory != ".", let local = try resolve(directory) { try missing(path, local) }
                    for command in step.commands { for target in try scriptPaths(command) {
                        guard !CheckSupport.matches(step.commands.joined(separator: "\n"), #"(?:^|[;&\n])\s*cd\s"#) else {
                            throw InspectionError.blocked("Shell directory changes need manual reference review.")
                        }
                        if let local = try resolve(directory == "." ? target : directory + "/" + target) { try missing(path, local) }
                    } }
                    for key in ["node-version-file", "python-version-file"] { if let file = step.inputs[key], let local = try resolve(file) { try missing(path, local) } }
                }
            }
            let findings = context.applyingExceptions(evidence.keys.sorted().map { subject in
                CheckSupport.finding(context, "files.projectReferences", subject, "Broken project references",
                    evidence[subject]!.sorted().joined(separator: "\n"), .setup, "link.badge.plus")
            }, policy: policy)
            return reasons.isEmpty ? .findings(findings) : .partial(findings, reasons.sorted().joined(separator: "\n"))
        })]
    }
    private static func isWorkflowRunRef(_ ref: String?) -> Bool {
        guard let ref else { return false }
        return CheckSupport.matches(ref, #"^\$\{\{\s*github\.event\.workflow_run\.head_sha\s*\|\|\s*github\.sha\s*\}\}$"#)
    }
    private static func checkoutPath(_ path: String) throws -> String {
        guard !path.hasPrefix("/"), !path.contains("$"), !path.contains("~"), !path.contains("\\"),
              !path.split(separator: "/").contains("..") else {
            throw InspectionError.blocked("Dynamic or escaping checkout paths need manual reference review.")
        }
        let parts = path.split(separator: "/").filter { $0 != "." }
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }
    private static func targets(_ value: Any?) throws -> [String] {
        guard let value else { return [] }
        if let target = value as? String { return [target] }
        if value is NSNull { return [] }
        if let object = value as? [String: Any] { return try object.values.flatMap { try targets($0) } }
        if let array = value as? [Any] { return try array.flatMap { try targets($0) } }
        throw InspectionError.blocked("Unsupported package entry point syntax.")
    }
    private static func stringArray(_ raw: String, yaml: Bool = false) throws -> [String] {
        if yaml, !raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") {
            return raw.split(separator: "\n").compactMap { InspectionConfig.scalar(String($0)) }
        }
        let matches = CheckSupport.captures(raw, #"["']([^"'\\]*)["']"#)
        let residue = matches.reduce(raw) { $0.replacingOccurrences(of: $1[0], with: "") }
        guard residue.allSatisfy({ "[], \n\r\t".contains($0) }) else { throw InspectionError.blocked("Unsupported workspace member syntax.") }
        return matches.map { $0[1] }
    }
    private static func workspace(_ patterns: [String], excludes: [String], manifest: String, directory: String, filename: String,
                                  context: RepositoryInspectionContext, evidence: inout [String: Set<String>]) throws {
        let exclusions = excludes + patterns.filter { $0.hasPrefix("!") }.map { String($0.dropFirst()) }
        for pattern in patterns where !pattern.hasPrefix("!") {
            let prefixed = directory.isEmpty ? pattern : directory + "/" + pattern
            let paths = try expand(prefixed, context: context)
            if paths.isEmpty, !exclusions.contains(pattern) { evidence[manifest, default: []].insert("Workspace member \(prefixed) matches no local directory.") }
            for path in paths {
                let relative = directory.isEmpty ? path : String(path.dropFirst(directory.count + 1))
                if exclusions.contains(where: { glob($0, relative) }) { continue }
                if try !context.isDirectory(path) || !context.exists(path + "/" + filename) {
                    evidence[manifest, default: []].insert("Workspace member \(path) has no \(filename).")
                }
            }
        }
    }
    private static func scriptPaths(_ source: String) throws -> [String] {
        // Recognize explicit script invocations; never infer arbitrary shell arguments as paths.
        let direct = #"(?:^|[;&|\n])\s*(\./[^\s;|&<>"']+)(?:\s|$|[;&|])"#
        let interpreted = #"(?:^|[;&|\n])\s*(?:python[0-9.]*|node|bash|sh|zsh|ruby)\s+(?:--?[A-Za-z-]+\s+)*["']?([^\s;|&<>"']+\.(?:py|js|mjs|cjs|sh|rb))["']?(?:\s|$|[;&|])"#
        let paths = (CheckSupport.captures(source, direct) + CheckSupport.captures(source, interpreted)).map { $0[1] }.filter { !$0.hasPrefix("http") }
        if !paths.isEmpty, CheckSupport.matches(source, #"(?:^|[;&|\n])\s*cd\s"#) {
            throw InspectionError.blocked("Shell directory changes need manual reference review.")
        }
        if CheckSupport.matches(source, #"(?:^|[;&|\n])\s*(?:python[0-9.]*|node|bash|sh|zsh|ruby)\s+["']?[^\s"']*[$~]"#) {
            throw InspectionError.blocked("Dynamic script paths need manual reference review.")
        }
        return paths
    }
    private static func glob(_ pattern: String, _ path: String) -> Bool {
        var regex = NSRegularExpression.escapedPattern(for: pattern)
        regex = regex.replacingOccurrences(of: #"\*\*"#, with: ".*").replacingOccurrences(of: #"\*"#, with: "[^/]*")
        return CheckSupport.matches(path, "^" + regex + "$")
    }
    /// Expand bounded local patterns without following directories outside the repository.
    private static func expand(_ pattern: String, context: RepositoryInspectionContext) throws -> [String] {
        guard !pattern.hasPrefix("/"), !pattern.contains("$"), !pattern.contains("?"), !pattern.contains("{"), !pattern.contains("["),
              !pattern.split(separator: "/").contains("..") else { throw InspectionError.blocked("Unsupported or escaping workspace pattern.") }
        let parts = pattern.split(separator: "/").map(String.init).filter { $0 != "." }
        var visited = 0
        func walk(_ directory: String, _ index: Int, _ depth: Int) throws -> [String] {
            visited += 1
            guard visited <= 256, depth <= 8 else { throw InspectionError.blocked("Project reference expansion exceeds inspection limits.") }
            if index == parts.count { return try context.localTargetExists(directory) ? [directory] : [] }
            let part = parts[index]
            if !part.contains("*") {
                let path = directory == "." ? part : directory + "/" + part
                guard try context.localTargetExists(path) else { return [] }
                if index + 1 < parts.count, !(try context.isDirectory(path)) { return [] }
                return try walk(path, index + 1, depth + 1)
            }
            guard try context.isDirectory(directory) else { return [] }
            var matches = part == "**" ? try walk(directory, index + 1, depth + 1) : []
            for name in try context.filenames(in: directory) where ![".git", "node_modules", ".venv", "DerivedData"].contains(name) {
                let path = directory == "." ? name : directory + "/" + name
                if part == "**" {
                    if try context.isDirectory(path) { matches += try walk(path, index, depth + 1) }
                } else if glob(part, name) { matches += try walk(path, index + 1, depth + 1) }
            }
            return Array(Set(matches)).sorted()
        }
        return try walk(".", 0, 0)
    }
}

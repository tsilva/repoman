import CryptoKit
import Foundation

/// Local custom skill identities only; never executes a skill or opens external skill contents.
enum RepositorySkillChecks {
    static let id = "skills.naming"

    static func checks() -> [RepositoryCheck] {
        [RepositoryCheck(id: id, title: "Skill naming rules", category: .setup, symbol: "tag", evaluate: { context in
            let policy = try RepositoryCheckPolicy.load(context)
            let paths = try inventory(context)
            guard !paths.isEmpty else { return .notApplicable("No local custom skill entrypoints or discovery links were found.") }
            var findings: [RepositoryFinding] = [], reasons: [String] = [], inspected = Set<String>()
            var needsOwnerPrefix = false
            let prefix: String?
            do { prefix = try expectedPrefix(context) }
            catch {
                prefix = nil
                reasons.append(".repoman.json: Repository label could not be inspected.")
            }
            let origins = SkillOrigins(context)
            if let reason = origins.reason { reasons.append(reason) }
            for path in paths {
                do {
                    let source: String
                    if path.hasSuffix("/SKILL.md") { source = path }
                    else {
                        let link = context.snapshot.url.appendingPathComponent(path)
                        let attributes = try FileManager.default.attributesOfItem(atPath: link.path)
                        guard attributes[.type] as? FileAttributeType == .typeSymbolicLink else { continue }
                        let target = link.resolvingSymlinksInPath()
                        if link.lastPathComponent != target.lastPathComponent {
                            findings.append(finding(context, path, "Discovery-link basename must match its target skill directory."))
                        }
                        do {
                            let entrypoint = try target.appendingPathComponent("SKILL.md").resourceValues(forKeys: [.isRegularFileKey])
                            guard entrypoint.isRegularFile == true else {
                                throw InspectionError.blocked("Discovery target has no regular SKILL.md entrypoint.")
                            }
                        } catch {
                            throw InspectionError.blocked("Discovery target entrypoint could not be verified.")
                        }
                        let root = context.snapshot.url.standardizedFileURL.resolvingSymlinksInPath()
                        // Externally owned/provider skills keep their own identities. Do not read their sources.
                        guard target.path.hasPrefix(root.path + "/") else { continue }
                        source = String(target.path.dropFirst(root.path.count + 1)) + "/SKILL.md"
                    }
                    guard inspected.insert(source).inserted else { continue }
                    let text = try context.readText(source)
                    let directory = ((source as NSString).deletingLastPathComponent as NSString).lastPathComponent
                    switch origins.ownership(source, text: text, context: context) {
                    case .imported: continue
                    case .unknown(let reason):
                        if reasons.count < 8 { reasons.append(source + ": " + reason) }
                        // A clear owner prefix still permits identity checks beside uncertain metadata.
                        guard let prefix, directory.hasPrefix(prefix + "_") else { continue }
                    case .owned: break
                    }
                    needsOwnerPrefix = true
                    var problems: [String] = []
                    if !validName(directory) {
                        problems.append("Skill directory must use <repo>_<skill>: lowercase letters/digits and hyphens, exactly one underscore, at most 64 characters.")
                    }
                    if let prefix, !directory.hasPrefix(prefix + "_") {
                        problems.append("Expected owning-repository prefix \(prefix)_; reusable skills require it too.")
                    }
                    // An indexed but locally deleted entrypoint cannot establish a current naming violation.
                    if !problems.isEmpty { findings.append(finding(context, source, problems.joined(separator: "\n"))) }
                    let name = try frontmatterName(text)
                    if name == nil {
                        findings.append(finding(context, source + "#name", "SKILL.md requires a name in a closed YAML frontmatter block."))
                    } else if name != directory {
                        findings.append(finding(context, source + "#name", "Frontmatter name must exactly match the skill directory and satisfy <repo>_<skill> naming (maximum 64 characters)."))
                    }
                    let ui = (source as NSString).deletingLastPathComponent + "/agents/openai.yaml"
                    if try context.exists(ui) {
                        let document = try context.yaml(ui)
                        if let raw = document.values["interface.default_prompt"] {
                            guard let prompt = simpleString(raw), !["|", ">", "|-", ">-"].contains(prompt) else {
                                throw InspectionError.blocked(ui + ": Unsupported default_prompt scalar; review its invocation manually.")
                            }
                            let invocations = CheckSupport.captures(prompt, #"\$([A-Za-z0-9_-]+)"#).map { $0[1] }
                            if !invocations.contains(directory) {
                                findings.append(finding(context, ui, "interface.default_prompt must explicitly invoke $\(directory)."))
                            }
                        }
                    }
                } catch {
                    if reasons.count < 8 {
                        let reason = error.localizedDescription
                        reasons.append(reason.hasPrefix(path + ":") ? reason : path + ": " + reason)
                    }
                }
            }
            if prefix == nil && needsOwnerPrefix { reasons.append("Owning repository label cannot be resolved unambiguously within 20 characters; provide a valid root .repoman.json short-name. Format and identity checks still ran.") }
            findings = context.applyingExceptions(findings, policy: policy)
            return reasons.isEmpty ? .findings(findings) : .partial(findings, reasons.joined(separator: "\n"))
        })]
    }

    private enum Ownership { case owned, imported, unknown(String) }

    /// Installed content must agree with local origin metadata. This is not publisher authentication.
    private struct SkillOrigins {
        let version: Int?
        let entries: [String: Any]
        let reason: String?
        init(_ context: RepositoryInspectionContext) {
            do {
                guard try context.exists("skills-lock.json") else {
                    version = nil; entries = [:]; reason = nil; return
                }
                let object = try context.jsonObject("skills-lock.json")
                guard let v = object["version"] as? Int, [1, 2].contains(v),
                      let skills = object["skills"] as? [String: Any], skills.count <= 500 else {
                    throw InspectionError.blocked("Unsupported skill origin inventory.")
                }
                version = v; entries = skills; reason = nil
            } catch {
                version = nil; entries = [:]
                reason = "skills-lock.json: Origin inventory cannot be verified; preserve ambiguous skill ownership."
            }
        }
        func ownership(_ path: String, text: String, context: RepositoryInspectionContext) -> Ownership {
            let folder = (path as NSString).deletingLastPathComponent
            let name = (folder as NSString).lastPathComponent
            guard let raw = entries[name] else {
                if reason != nil || providerClaim(text) {
                    return .unknown("Imported ownership has no verifiable matching lock entry.")
                }
                return .owned
            }
            guard let entry = raw as? [String: Any], entry["sourceType"] as? String == "github",
                  let source = entry["source"] as? String,
                  CheckSupport.matches(source, #"^[A-Za-z0-9_-][A-Za-z0-9_.-]*/[A-Za-z0-9_-][A-Za-z0-9_.-]*$"#),
                  let repository = GitHubCI.repository("https://github.com/" + source) else {
                return .unknown("Skill origin provider or repository is unsupported or ambiguous.")
            }
            if let url = entry["sourceUrl"] {
                guard let url = url as? String, let declared = GitHubCI.repository(url),
                      declared.owner.lowercased() == repository.owner.lowercased(),
                      declared.name.lowercased() == repository.name.lowercased() else {
                    return .unknown("Skill origin URLs disagree.")
                }
            }
            if let owner = GitHubCI.repository(context.snapshot.remoteURL),
               owner.owner.lowercased() == repository.owner.lowercased(),
               owner.name.lowercased() == repository.name.lowercased() { return .owned }
            guard let version, let skillPath = entry["skillPath"] as? String,
                  safePath(skillPath), (skillPath as NSString).lastPathComponent == "SKILL.md",
                  (((skillPath as NSString).deletingLastPathComponent) as NSString).lastPathComponent == name,
                  let expected = entry["computedHash"] as? String,
                  CheckSupport.matches(expected, #"^[a-f0-9]{64}$"#) else {
                return .unknown("Skill origin path or content hash is unavailable.")
            }
            do {
                guard try frontmatterName(text) == name,
                      try folderHash(context, folder: folder, version: version) == expected else {
                    return .unknown("Installed skill does not match its locked origin identity/content; preserve its ID pending review.")
                }
            } catch { return .unknown("Skill origin content could not be verified within supported path/size bounds.") }
            return .imported
        }
        private func providerClaim(_ text: String) -> Bool {
            let lines = text.components(separatedBy: .newlines)
            guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { return false }
            return CheckSupport.matches(lines[1..<end].joined(separator: "\n"), #"(?m)^\s+(?:source|author):\s*\S"#)
        }
    }

    private static func safePath(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count <= 512 && !path.contains("\\") &&
            !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// v1 uses en-US collation for bounded ASCII paths; unsupported/mismatched origins stay unknown.
    /// v2 follows the upstream portable framed-byte hash; links remain conservatively unsupported.
    private static func folderHash(_ context: RepositoryInspectionContext, folder: String, version: Int) throws -> String {
        var files: [(String, Data)] = [], total = 0, entries = 0
        let root = context.snapshot.url.standardizedFileURL.resolvingSymlinksInPath()
        func collect(_ relative: String, depth: Int) throws {
            guard depth <= 12 else { throw InspectionError.blocked("Skill origin nesting exceeds the limit.") }
            let directory = root.appendingPathComponent(folder + (relative.isEmpty ? "" : "/" + relative))
            guard directory.resolvingSymlinksInPath() == directory.standardizedFileURL else {
                throw InspectionError.blocked("Linked skill origin directories need review.")
            }
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
                entries += 1
                guard entries <= 1_024 else { throw InspectionError.blocked("Skill origin inventory exceeds the limit.") }
                if version == 2 && name == "metadata.json" { continue }
                let path = relative.isEmpty ? name : relative + "/" + name
                guard safePath(path), version != 1 || path.utf8.allSatisfy({ $0 < 128 }) else {
                    throw InspectionError.blocked("Unsupported skill origin path.")
                }
                let attributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path)
                let type = attributes[.type] as? FileAttributeType
                if type == .typeDirectory {
                    let excluded = version == 1 ? [".git", "node_modules"] : [".git", "__pycache__", "__pypackages__"]
                    if !excluded.contains(name) { try collect(path, depth: depth + 1) }
                } else {
                    guard type == .typeRegular, files.count < 256 else {
                        throw InspectionError.blocked("Unsupported skill origin entry or file count.")
                    }
                    var bytes = try context.readSkillFile(folder + "/" + path, maximumBytes: 1_048_576)
                    total += bytes.count
                    guard total <= 8_388_608 else { throw InspectionError.blocked("Skill origin bytes exceed the limit.") }
                    if version == 2 && !bytes.contains(0) {
                        let input = Array(bytes)
                        var output = Data(); var index = 0
                        while index < input.count {
                            if input[index] == 13 && index + 1 < input.count && input[index + 1] == 10 { index += 1 }
                            output.append(input[index]); index += 1
                        }
                        bytes = output
                    }
                    files.append((path, bytes))
                }
            }
        }
        try collect("", depth: 0)
        files.sort { version == 1 ? $0.0.compare($1.0, locale: Locale(identifier: "en_US")) == .orderedAscending :
            $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
        var hash = SHA256()
        for (path, bytes) in files {
            hash.update(data: Data(path.utf8))
            if version == 2 { hash.update(data: Data([0])); hash.update(data: Data(String(bytes.count).utf8)); hash.update(data: Data([0])) }
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func finding(_ context: RepositoryInspectionContext, _ subject: String, _ evidence: String) -> RepositoryFinding {
        CheckSupport.finding(context, id, subject, "Skill naming rules", evidence, .setup, "tag")
    }

    private static func validName(_ name: String) -> Bool {
        name.utf8.count <= 64 && CheckSupport.matches(name, #"^[a-z0-9]+(?:-[a-z0-9]+)*_[a-z0-9]+(?:-[a-z0-9]+)*$"#)
    }

    private static func inventory(_ context: RepositoryInspectionContext) throws -> [String] {
        let patterns = [":(glob)**/SKILL.md", ":(glob)**/.agents/skills/*", ":(glob)**/.codex/skills/*"]
        let data = try context.gitRead(["ls-files", "--cached", "--others", "--exclude-standard", "-z", "--"] + patterns)
        guard let text = String(data: data, encoding: .utf8) else { throw InspectionError.blocked("Skill paths are not UTF-8.") }
        let paths = Set(text.split(separator: "\0").map(String.init)).filter { path in
            let parts = path.split(separator: "/").map(String.init)
            guard !parts.contains(where: { [".system", "node_modules", "vendor", "third-party", "third_party", "plugins", "fixtures", ".git"].contains($0) }) else { return false }
            if path.hasSuffix("/SKILL.md"), parts.count >= 3 {
                let parent = Array(parts.dropLast(2))
                return parent == ["skills"] || (parent.count >= 2 && parent.last == "skills" && [".agents", ".codex"].contains(parent[parent.count - 2]))
            }
            return parts.count >= 3 && parts[parts.count - 2] == "skills" && [".agents", ".codex"].contains(parts[parts.count - 3])
        }.sorted()
        guard paths.count <= 500 else { throw InspectionError.blocked("More than 500 skill entrypoints/discovery links need inspection.") }
        return paths
    }

    private static func expectedPrefix(_ context: RepositoryInspectionContext) throws -> String? {
        if let label = try RepoManManifest.object(context)["short-name"] as? String,
           (1...20).contains(label.utf8.count), CheckSupport.matches(label, #"^[A-Za-z0-9_-]+$"#),
           let prefix = normalizedLabel(label) { return prefix }
        if try context.exists(".repo-metadata.toml") {
            let source = try context.readText(".repo-metadata.toml")
            if let metadata = try? InspectionConfig.toml(source, allSections: true),
               let raw = metadata.values["short-name"], raw.first == "\"" || raw.first == "'",
               let label = simpleString(raw), (1...20).contains(label.utf8.count),
               CheckSupport.matches(label, #"^[A-Za-z0-9_-]+$"#), let prefix = normalizedLabel(label) {
                return prefix
            }
        }
        let name: String
        if let remote = context.snapshot.remoteURL, !remote.isEmpty {
            if let repository = GitHubCI.repository(remote) { name = repository.name }
            else {
                guard !remote.contains(where: { $0.isWhitespace }), !remote.contains("?"), !remote.contains("#"),
                      let last = remote.split(separator: "/").last?.split(separator: ":").last else { return nil }
                let component = String(last)
                name = component.hasSuffix(".git") ? String(component.dropLast(4)) : component
            }
        } else { name = context.snapshot.url.lastPathComponent }
        guard name.utf8.count <= 20 else { return nil }
        return normalizedLabel(name)
    }

    private static func normalizedLabel(_ label: String) -> String? {
        let label = label.lowercased().replacingOccurrences(of: "_", with: "-")
        return CheckSupport.matches(label, #"^[a-z0-9]+(?:-[a-z0-9]+)*$"#) ? label : nil
    }

    /// Read only the root name field; unrelated folded descriptions need no YAML interpreter.
    private static func frontmatterName(_ text: String) throws -> String? {
        let lines = text.components(separatedBy: .newlines)
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(where: { $0 == "---" || $0 == "..." }) else { return nil }
        let names = lines[1..<end].filter { CheckSupport.matches($0, #"^(?:name|\"name\"|'name')\s*:"#) }
        guard names.count <= 1 else { throw InspectionError.blocked("Duplicate frontmatter name fields require review.") }
        guard let line = names.first, let colon = line.firstIndex(of: ":") else { return nil }
        let raw = InspectionConfig.withoutComment(String(line[line.index(after: colon)...]))
        guard let name = simpleString(raw), !name.isEmpty else { return nil }
        guard !CheckSupport.matches(name, #"^[!&*|>{\[]"#) else { throw InspectionError.blocked("Unsupported frontmatter name scalar requires review.") }
        return name
    }

    private static func simpleString(_ raw: String) -> String? {
        let raw = InspectionConfig.withoutComment(raw)
        if raw.first == "\"" {
            return (try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed])) as? String
        }
        if raw.first == "'" {
            guard raw.count >= 2, raw.last == "'" else { return nil }
            return String(raw.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        return raw
    }
}

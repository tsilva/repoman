import Foundation

struct PublishedRepositoryMetadata: Sendable {
    let description: String?
    let branch: String
    let sha: String
    let readme: String?
}

struct GitHubRepositoryAbout: Decodable, Sendable {
    let description: String?
    let homepage: String?

    static func load(_ repository: GitHubCI.Repository, run: ([String]) throws -> Data = { try GitHubCLI.run($0) }) throws -> Self {
        let data = try run(["api", "--hostname", "github.com", "repos/\(repository.owner)/\(repository.name)"])
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

extension GitHubRepositoryAbout {
    private enum CodingKeys: String, CodingKey { case description, homepage }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        description = try fields.decode(String?.self, forKey: .description)
        homepage = try fields.decode(String?.self, forKey: .homepage)
    }
}

enum RepoManManifest {
    static let path = ".repoman.json"
    static let legacyPath = ".repoman.yaml"

    /// Shared repository metadata is data; consumers need no RepoMan installation.
    static func object(_ context: RepositoryInspectionContext) throws -> [String: Any] {
        guard try context.exists(path) else { return [:] }
        return try object(Data(context.readText(path).utf8))
    }

    static func object(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw InspectionError.blocked("Invalid .repoman.json object.")
        }
        try rejectDuplicateKeys(data)
        struct Header: Decodable { var version: Int? }
        let header = try JSONDecoder().decode(Header.self, from: data)
        guard header.version == nil || header.version == 1 else {
            throw InspectionError.blocked("Unsupported .repoman.json version.")
        }
        return object
    }

    static func rejectDuplicateKeys(_ data: Data) throws {
        // JSONSerialization accepts duplicate keys. Reject them at every depth,
        // including equivalent escaped spellings, before any policy is consumed.
        let bytes = Array(data)
        var objects: [Set<String>?] = [], index = 0
        while index < bytes.count {
            switch bytes[index] {
            case 123: objects.append([])
            case 91: objects.append(nil)
            case 125, 93: objects.removeLast()
            case 34:
                let start = index
                index += 1
                while index < bytes.count {
                    if bytes[index] == 92 { index += 2; continue }
                    if bytes[index] == 34 { break }
                    index += 1
                }
                var next = index + 1
                while next < bytes.count, [9, 10, 13, 32].contains(bytes[next]) { next += 1 }
                if next < bytes.count, bytes[next] == 58, var keys = objects.last ?? nil {
                    let key = try JSONDecoder().decode(String.self, from: Data(bytes[start...index]))
                    guard keys.insert(key).inserted else { throw InspectionError.blocked("Duplicate .repoman.json setting.") }
                    objects[objects.count - 1] = keys
                }
            default: break
            }
            index += 1
        }
    }

    static func metadataPath(_ key: String, in context: RepositoryInspectionContext) throws -> String {
        try object(context)[key] != nil ? path : legacyPath
    }

    static func metadata(_ key: String, in context: RepositoryInspectionContext) throws -> String? {
        let object = try object(context)
        if let raw = object[key] {
            let invalid = InspectionError.blocked("Invalid \(key) in \(path).")
            if key == "github-url", raw is NSNull { return "" }
            guard let value = raw as? String, !value.isEmpty,
                  value == value.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !value.unicodeScalars.contains(where: CharacterSet.newlines.contains) else { throw invalid }
            if key == "tagline" {
                guard value.unicodeScalars.count <= 350 else { throw invalid }
            } else {
                guard let url = URLComponents(string: value), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                      url.host?.isEmpty == false, url.user == nil, url.password == nil,
                      !value.contains(where: \.isWhitespace) else { throw invalid }
            }
            return value
        }
        guard try context.exists(legacyPath) else { return nil }
        let values = try context.yaml(legacyPath).values
        guard let raw = values[key] else { return nil }
        let requirement = key == "tagline" ? "a single-line plain-text tagline of at most 350 characters" : "an absolute HTTP or HTTPS URL without credentials, or unquoted null"
        let invalid = InspectionError.blocked("Invalid \(key) in \(path). Use \(requirement).")
        guard values["version"] == "1", !values.keys.contains(where: { $0.hasPrefix(key + ".") }) else { throw invalid }
        // An empty expected Website is distinct from an absent key.
        if key == "github-url", raw == "null" { return "" }
        guard let value = textScalar(raw), !value.isEmpty,
              value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !value.unicodeScalars.contains(where: CharacterSet.newlines.contains) else { throw invalid }
        if key == "tagline" {
            guard value.unicodeScalars.count <= 350 else { throw invalid }
        } else {
            guard let url = URLComponents(string: value), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  url.host?.isEmpty == false, url.user == nil, url.password == nil,
                  !value.contains(where: \.isWhitespace) else { throw invalid }
        }
        return value
    }

    private static func textScalar(_ raw: String) -> String? {
        guard let first = raw.first else { return nil }
        if raw.hasPrefix("\"") {
            return try? JSONDecoder().decode(String.self, from: Data(raw.utf8))
        }
        if raw.hasPrefix("'") {
            guard CheckSupport.matches(raw, #"^'(?:[^']|'')*'\z"#) else { return nil }
            return String(raw.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        guard !raw.contains("\n"), !raw.contains(": "),
              !"[{>|!&*@`".contains(first), !raw.hasPrefix("- "),
              !["null", "~"].contains(raw.lowercased()) else { return nil }
        return raw
    }
}

enum RepositoryMetadataChecks {
    typealias Loader = @Sendable (RepositorySnapshot) async throws -> PublishedRepositoryMetadata
    typealias VisibilityLoader = @Sendable (GitHubCI.Repository) async throws -> GitHubRepositoryVisibility
    typealias AboutLoader = @Sendable (GitHubCI.Repository) async throws -> GitHubRepositoryAbout
    static func checks(load: Loader? = nil, loadVisibility: VisibilityLoader? = nil,
                       loadAbout: @escaping AboutLoader = { repository in
                           try await Task.detached(priority: .utility) { try GitHubRepositoryAbout.load(repository) }.value
                       }) -> [RepositoryCheck] {
        [CheckSupport.check("github.description", "GitHub description drift", .documentation, "text.bubble", inspect: { context, _ in
            guard let repository = GitHubCI.repository(context.snapshot.remoteURL) else { throw InspectionError.notApplicable("No supported GitHub remote.") }
            let subject = repository.owner + "/" + repository.name
            if let tagline = try RepoManManifest.metadata("tagline", in: context) {
                let about = try await context.githubAbout.value { try await loadAbout(repository) }
                guard about.description != tagline else { return [] }
                return [CheckSupport.finding(context, "github.description", subject,
                    "GitHub description drift", "\(try RepoManManifest.metadataPath("tagline", in: context)) tagline: \(tagline)\nGitHub description: \(about.description ?? "(empty)")", .documentation, "text.bubble")]
            }
            let metadata: PublishedRepositoryMetadata
            if let load { metadata = try await load(context.snapshot) }
            else {
                let result = try await PublishedMetadataCache.shared.load(context.snapshot, allowCached: context.allowCachedRemoteMetadata)
                metadata = result.metadata
                if result.cached { context.markCached("github.description") }
            }
            guard let readme = metadata.readme, let tagline = try GitHubTagline.tagline(readme) else { throw InspectionError.notApplicable("The published README has no description-sync tagline contract.") }
            guard (metadata.description ?? "") != tagline else { return [] }
            return [CheckSupport.finding(context, "github.description", subject,
                "GitHub description drift", "Published README on \(metadata.branch) at \(metadata.sha.prefix(8)) declares: \(tagline)\nGitHub description: \(metadata.description ?? "(empty)"). Local and feature-branch README changes are not used.", .documentation, "text.bubble")]
        }), CheckSupport.check("docs.readmeTagline", "README tagline drift", .documentation, "doc.text", inspect: { context, _ in
            guard let expected = try RepoManManifest.metadata("tagline", in: context) else {
                throw InspectionError.notApplicable("No tagline declared in .repoman.json.")
            }
            let path = GitHubTagline.readmePath(try CheckSupport.rootFiles(context))
            let actual = try path.flatMap { try GitHubTagline.tagline(context.readText($0), source: "Local") }
            guard actual != expected else { return [] }
            let evidence = path.map { "\($0) marked tagline: \(actual ?? "(missing)")" } ?? "No root README found."
            return [CheckSupport.finding(context, "docs.readmeTagline", path ?? "README.md", "README tagline drift",
                "\(try RepoManManifest.metadataPath("tagline", in: context)) tagline: \(expected)\n\(evidence)", .documentation, "doc.text")]
        }), CheckSupport.check("github.website", "GitHub website URL drift", .documentation, "link", inspect: { context, _ in
            guard let expected = try RepoManManifest.metadata("github-url", in: context) else {
                throw InspectionError.notApplicable("No github-url declared in .repoman.json.")
            }
            guard let repository = GitHubCI.repository(context.snapshot.remoteURL) else {
                throw InspectionError.notApplicable("No supported GitHub remote.")
            }
            let about = try await context.githubAbout.value { try await loadAbout(repository) }
            let actual = about.homepage ?? ""
            guard actual != expected else { return [] }
            return [CheckSupport.finding(context, "github.website", repository.owner + "/" + repository.name,
                "GitHub website URL drift", "\(try RepoManManifest.metadataPath("github-url", in: context)) github-url: \(expected.isEmpty ? "(empty)" : expected)\nGitHub Website: \(actual.isEmpty ? "(empty)" : actual)", .documentation, "link")]
        }), RepositoryCheck(id: "github.privateVisibility", title: "Private repository visibility", category: .setup, symbol: "lock.shield", evaluate: { context in
            try await privateVisibility(context, load: loadVisibility)
        })]
    }

    private static func privateVisibility(_ context: RepositoryInspectionContext, load: VisibilityLoader?) async throws -> RepositoryCheckResult {
        let policy = try RepositoryCheckPolicy.load(context)
        let localPrefix = policy.matchingPrivateNamePrefix(context.snapshot.name) ??
            policy.matchingPrivateNamePrefix(context.snapshot.url.lastPathComponent)
        let remotes: [String]
        do { remotes = try remoteLines(context, ["remote"]) }
        catch { return .unavailable("Git remote configuration could not be read; private visibility cannot be verified.") }
        var repositories: [String: (repository: GitHubCI.Repository, prefix: String)] = [:]
        var reasons: [String] = []
        for remote in remotes {
            for direction in ["fetch", "push"] {
                do {
                    let urls = try remoteLines(context, ["remote", "get-url", "--all"] + (direction == "push" ? ["--push"] : []) + ["--", remote])
                    guard !urls.isEmpty else { throw InspectionError.blocked("No remote URL.") }
                    for url in urls {
                        guard let repository = GitHubCI.repository(url) else {
                            if localPrefix != nil { reasons.append("A configured \(direction) destination is not a supported GitHub remote; private visibility cannot be verified.") }
                            continue
                        }
                        guard let prefix = localPrefix ?? policy.matchingPrivateNamePrefix(repository.name) else { continue }
                        repositories[(repository.owner + "/" + repository.name).lowercased()] = (repository, prefix)
                    }
                } catch {
                    // Remote URLs can contain credentials; do not expose Git's diagnostics.
                    reasons.append("A configured \(direction) destination could not be read; private visibility cannot be verified.")
                }
            }
        }
        guard !repositories.isEmpty || !reasons.isEmpty else {
            return .notApplicable("No configured remotes require the private-name visibility policy.")
        }
        var findings: [RepositoryFinding] = []
        for key in repositories.keys.sorted() {
            guard let (repository, prefix) = repositories[key] else { continue }
            let subject = repository.owner + "/" + repository.name
            do {
                let visibility: GitHubRepositoryVisibility
                if let load { visibility = try await load(repository) }
                else {
                    let result = try await RepositoryVisibilityCache.shared.load(repository, allowCached: context.allowCachedRemoteMetadata)
                    visibility = result.visibility
                    if result.cached { context.markCached("github.privateVisibility") }
                }
                if visibility != .private {
                    let trigger = localPrefix != nil ? "The local folder name" : "The GitHub repository name"
                    findings.append(CheckSupport.finding(context, "github.privateVisibility", subject,
                        "Private-named repository is not private", "\(trigger) starts with \(prefix), but \(subject) has \(visibility.rawValue.lowercased()) GitHub visibility. This destination must be private.", .setup, "lock.shield", severity: .blocked))
                }
            } catch {
                reasons.append("\(subject): GitHub private visibility could not be verified. Check repository access and gh authentication.")
            }
        }
        findings = context.applyingExceptions(findings, policy: policy)
        return reasons.isEmpty ? .findings(findings) : .partial(findings, Set(reasons).sorted().joined(separator: "\n"))
    }

    private static func remoteLines(_ context: RepositoryInspectionContext, _ arguments: [String]) throws -> [String] {
        let data = try context.gitRead(arguments)
        guard let text = String(data: data, encoding: .utf8) else { throw InspectionError.blocked("Git remote configuration is not UTF-8.") }
        return text.split(separator: "\n").map(String.init)
    }
}

enum GitHubRepositoryVisibility: String, Decodable, Sendable {
    case `private` = "PRIVATE", `public` = "PUBLIC", `internal` = "INTERNAL"

    static let query = """
    query($owner: String!, $name: String!) {
      repository(owner: $owner, name: $name) { visibility }
    }
    """
    static func load(_ repository: GitHubCI.Repository, run: ([String]) throws -> Data = { try GitHubCLI.run($0) }) throws -> Self {
        return try decode(run(["api", "graphql", "--hostname", "github.com", "--raw-field", "query=" + query,
            "--raw-field", "owner=" + repository.owner, "--raw-field", "name=" + repository.name]))
    }
    static func decode(_ data: Data) throws -> Self {
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.errors?.isEmpty ?? true else {
            throw InspectionError.blocked("GitHub visibility inspection failed: " + response.errors!.map(\.message).joined(separator: "; "))
        }
        guard let visibility = response.data?.repository?.visibility else {
            throw InspectionError.blocked("GitHub repository visibility is unavailable. Check repository access and gh authentication.")
        }
        return visibility
    }
    private struct Response: Decodable { let data: Payload?; let errors: [APIError]? }
    private struct APIError: Decodable { let message: String }
    private struct Payload: Decodable { let repository: Repository? }
    private struct Repository: Decodable { let visibility: GitHubRepositoryVisibility? }
}

/// Visibility does not depend on a README or a published default branch (empty repositories are checked too).
actor RepositoryVisibilityCache {
    static let shared = RepositoryVisibilityCache()
    private var values: [String: (date: Date, visibility: GitHubRepositoryVisibility)] = [:]
    func load(_ repository: GitHubCI.Repository, allowCached: Bool, now: Date = Date(),
              loader: RepositoryMetadataChecks.VisibilityLoader = { repository in
                  try await Task.detached(priority: .utility) { try GitHubRepositoryVisibility.load(repository) }.value
              }) async throws -> (visibility: GitHubRepositoryVisibility, cached: Bool) {
        let key = (repository.owner + "/" + repository.name).lowercased()
        if allowCached, let value = values[key], (0..<600).contains(now.timeIntervalSince(value.date)) { return (value.visibility, true) }
        let visibility = try await loader(repository)
        if values.count >= 500, values[key] == nil, let oldest = values.min(by: { $0.value.date < $1.value.date })?.key { values.removeValue(forKey: oldest) }
        values[key] = (now, visibility)
        return (visibility, false)
    }
}

/// Background refresh may reuse metadata for ten minutes; forced checks always bypass it.
actor PublishedMetadataCache {
    static let shared = PublishedMetadataCache()
    private var values: [String: (date: Date, metadata: PublishedRepositoryMetadata)] = [:]
    func load(_ snapshot: RepositorySnapshot, allowCached: Bool, now: Date = Date(),
              loader: RepositoryMetadataChecks.Loader = { snapshot in
                  try await Task.detached(priority: .utility) { try GitHubTagline.load(snapshot) }.value
              }) async throws -> (metadata: PublishedRepositoryMetadata, cached: Bool) {
        guard let repository = GitHubCI.repository(snapshot.remoteURL) else { throw InspectionError.blocked("A GitHub remote is required.") }
        let key = repository.owner + "/" + repository.name
        if allowCached, let value = values[key], (0..<600).contains(now.timeIntervalSince(value.date)) { return (value.metadata, true) }
        let metadata = try await loader(snapshot)
        if values.count >= 500, values[key] == nil, let oldest = values.min(by: { $0.value.date < $1.value.date })?.key { values.removeValue(forKey: oldest) }
        values[key] = (now, metadata)
        return (metadata, false)
    }
}

enum GitHubTagline {
    static func readmePath(_ names: [String]) -> String? {
        let readmes = names.filter(RepositoryIssueCatalog.isReadme)
        return readmes.contains("README.md") ? "README.md" : readmes.min()
    }

    // Discover the published README path without requesting nonexistent files (GitHub treats those as errors).
    static let query = """
    query($owner: String!, $name: String!) {
      repository(owner: $owner, name: $name) {
        description
        defaultBranchRef {
          name
          target { ... on Commit {
            oid
            tree { entries { name type } }
          } }
        }
      }
    }
    """
    static let readmeQuery = """
    query($owner: String!, $name: String!, $path: String!) {
      repository(owner: $owner, name: $name) {
        description
        defaultBranchRef {
          name
          target { ... on Commit {
            oid
            readme: file(path: $path) { object { ... on Blob { text byteSize isBinary } } }
          } }
        }
      }
    }
    """
    static func load(_ snapshot: RepositorySnapshot, run: ([String]) throws -> Data = { try GitHubCLI.run($0) }) throws -> PublishedRepositoryMetadata {
        guard let repository = GitHubCI.repository(snapshot.remoteURL) else { throw InspectionError.blocked("A GitHub remote is required.") }
        let arguments = ["api", "graphql", "--hostname", "github.com", "--raw-field", "owner=" + repository.owner, "--raw-field", "name=" + repository.name]
        let discovery = try run(arguments + ["--raw-field", "query=" + query])
        let response = try JSONDecoder().decode(Response.self, from: discovery)
        let metadata = try decode(discovery)
        guard let entries = response.data?.repository?.defaultBranchRef?.target?.tree?.entries, entries.count <= 200 else {
            throw InspectionError.blocked("Published README discovery is unavailable or exceeds 200 root entries.")
        }
        guard let path = readmePath(entries.filter { $0.type == "blob" }.map(\.name)) else { return metadata }
        // This request reads description and README from the same latest default-branch commit.
        let latest = try decode(run(arguments + ["--raw-field", "query=" + readmeQuery, "--raw-field", "path=" + path]))
        guard latest.readme != nil else { throw InspectionError.blocked("Published README changed or became unreadable during inspection.") }
        return latest
    }
    static func decode(_ data: Data) throws -> PublishedRepositoryMetadata {
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.errors?.isEmpty ?? true else { throw InspectionError.blocked("GitHub metadata inspection failed: " + response.errors!.map(\.message).joined(separator: "; ")) }
        guard let repository = response.data?.repository, let branch = repository.defaultBranchRef,
              let target = branch.target, !target.oid.isEmpty else { throw InspectionError.blocked("GitHub has no readable published default branch.") }
        let entries = [target.readme].compactMap { $0 }
        var readme: String?
        for entry in entries {
            guard let blob = entry.object, blob.isBinary == false, let size = blob.byteSize, size <= 1_048_576, let text = blob.text else {
                throw InspectionError.blocked("Published README is binary, unreadable, or exceeds 1 MiB.")
            }
            if text.contains("repo-tagline:") { readme = text; break }
            if readme == nil { readme = text }
        }
        return PublishedRepositoryMetadata(description: repository.description, branch: branch.name, sha: target.oid, readme: readme)
    }
    static func tagline(_ original: String, source: String = "Published") throws -> String? {
        let start = "<!-- repo-tagline:start -->", end = "<!-- repo-tagline:end -->"
        let fragments = CheckSupport.captures(original, #"<!--\s*repo-tagline\b|repo-tagline\s*:\s*(?:start|end)\s*-->"#)
        guard !fragments.isEmpty else { return nil }
        let readme = try withoutManagedArchiveNotice(original, source: source)
        guard original.components(separatedBy: start).count == 2, original.components(separatedBy: end).count == 2,
              fragments.count == 2, let a = readme.range(of: start), let b = readme.range(of: end), a.upperBound <= b.lowerBound else {
            throw InspectionError.blocked("\(source) README has invalid or duplicate tagline markers.")
        }
        let prefix = String(readme[..<a.lowerBound])
        guard CheckSupport.matches(readme.trimmingCharacters(in: .whitespacesAndNewlines), #"^<p\s+align="center"\s*>"#),
              let headerEnd = readme.range(of: "</p>"), b.upperBound <= headerEnd.lowerBound,
              !prefix.contains("```"), !prefix.contains("~~~") else {
            throw InspectionError.blocked("\(source) tagline must be inside the opening centered header and outside code fences.")
        }
        let block = String(readme[a.upperBound..<b.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = CheckSupport.captures(block, #"^<strong>([^<>]*)</strong>$"#).first else {
            throw InspectionError.blocked("\(source) tagline must contain one plain-text strong element.")
        }
        var text = match[1]
        let entities = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "]
        let entityPattern = try NSRegularExpression(pattern: #"&(#x[0-9a-fA-F]+|#\d+|[a-z]+);"#)
        let entityMatches = entityPattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in entityMatches.reversed() {
            guard let keyRange = Range(match.range(at: 1), in: text), let range = Range(match.range, in: text) else {
                throw InspectionError.blocked("Invalid entity range in \(source.lowercased()) tagline.")
            }
            let key = String(text[keyRange])
            let replacement: String?
            if key.hasPrefix("#") {
                let number = key.hasPrefix("#x") ? UInt32(key.dropFirst(2), radix: 16) : UInt32(key.dropFirst())
                replacement = number.flatMap(UnicodeScalar.init).map(String.init)
            } else { replacement = entities[key] }
            guard let replacement else { throw InspectionError.blocked("Unsupported HTML entity in \(source.lowercased()) tagline.") }
            text.replaceSubrange(range, with: replacement)
        }
        text = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        guard !text.isEmpty, text.unicodeScalars.count <= 350, !text.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw InspectionError.blocked("\(source) tagline is empty, contains controls, or exceeds GitHub's 350-character limit.")
        }
        return text
    }
    private static func withoutManagedArchiveNotice(_ original: String, source: String) throws -> String {
        let fragments = CheckSupport.captures(original, #"<!--\s*archive-repo\b|archive-repo\s*:\s*deprecation-notice\s*:\s*(?:start|end)\s*-->"#)
        guard !fragments.isEmpty else { return original }
        let start = "<!-- archive-repo:deprecation-notice:start -->", end = "<!-- archive-repo:deprecation-notice:end -->"
        let text = original.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard fragments.count == 2, text.components(separatedBy: start).count == 2,
              text.components(separatedBy: end).count == 2, text.hasPrefix(start + "\n"),
              let close = text.range(of: end) else {
            throw InspectionError.blocked("\(source) README has malformed, duplicate or misplaced archive-repo notice markers.")
        }
        let body = String(text[text.index(text.startIndex, offsetBy: start.count + 1)..<close.lowerBound])
        let lines = body.components(separatedBy: "\n")
        let rationale = lines.dropFirst(3).dropLast()
        guard lines.count >= 5, Array(lines.prefix(3)) == ["> [!WARNING]", "> **Deprecated**", ">"],
              lines.last == "", rationale.allSatisfy({ $0 == ">" || $0.hasPrefix("> ") }),
              rationale.contains(where: { !$0.dropFirst().trimmingCharacters(in: .whitespaces).isEmpty }),
              !body.contains("```"), !body.contains("~~~"), text[close.upperBound...].hasPrefix("\n") else {
            throw InspectionError.blocked("\(source) README archive-repo notice must be one complete quoted deprecation callout before the opening header.")
        }
        return String(text[close.upperBound...])
    }
    private struct Response: Decodable { let data: Payload?; let errors: [APIError]? }
    private struct APIError: Decodable { let message: String }
    private struct Payload: Decodable { let repository: Repository? }
    private struct Repository: Decodable { let description: String?; let defaultBranchRef: Branch? }
    private struct Branch: Decodable { let name: String; let target: Commit? }
    private struct Commit: Decodable { let oid: String; let readme: Entry?; let tree: Tree? }
    private struct Tree: Decodable { let entries: [TreeEntry] }
    private struct TreeEntry: Decodable { let name: String; let type: String }
    private struct Entry: Decodable { let object: Blob? }
    private struct Blob: Decodable { let text: String?; let byteSize: Int?; let isBinary: Bool? }
}

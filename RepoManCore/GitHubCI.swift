import Foundation
import Darwin

struct CIBranchStatus: Sendable {
    let name: String
    let sha: String
    let checks: [CICheckStatus]
}
struct CILocation: Sendable, Equatable {
    let path: String
    let line: Int
    let rule: String
}
struct CICheckStatus: Sendable {
    let name: String
    let result: String
    let url: URL?
    var workflow: String? = nil
    var event: String? = nil
    var app: String? = nil
    var locations: [CILocation] = []
    var locationsTruncated: Bool = false
    var failed: Bool { ["FAILURE", "ERROR", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE"].contains(result) }
    var finished: Bool { failed || ["SUCCESS", "NEUTRAL", "SKIPPED"].contains(result) }
}

enum GitHubCI {
    struct Repository: Equatable, Sendable { let owner: String; let name: String }

    static func repository(_ remote: String?) -> Repository? {
        guard let remote else { return nil }
        let url: URL?
        if remote.hasPrefix("git@github.com:") {
            url = URL(string: "https://github.com/" + remote.dropFirst("git@github.com:".count))
        } else { url = URL(string: remote) }
        guard let url, url.host?.lowercased() == "github.com", ["https", "http", "ssh"].contains(url.scheme) else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return nil }
        let name = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard !name.isEmpty, !parts[0].isEmpty, (parts[0] + name).unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return Repository(owner: parts[0], name: name)
    }

    // One read-only query gathers Checks API and legacy status results for both branch tips.
    static let query = """
    query($owner: String!, $name: String!, $ref: String!) {
      repository(owner: $owner, name: $name) {
        defaultBranchRef { ...BranchCI }
        currentBranch: ref(qualifiedName: $ref) { ...BranchCI }
      }
    }
    fragment BranchCI on Ref {
      name
      target {
        ... on Commit {
          oid
          statusCheckRollup {
            contexts(first: 100) {
              pageInfo { hasNextPage }
              nodes {
                __typename
                ... on CheckRun {
                  name status conclusion detailsUrl startedAt
                  annotations(first: 20) { pageInfo { hasNextPage } nodes { path title location { start { line } } } }
                  checkSuite { createdAt app { slug } workflowRun { runNumber event workflow { name } } }
                }
                ... on StatusContext { context state targetUrl createdAt }
              }
            }
          }
        }
      }
    }
    """

    static func load(_ snapshot: RepositorySnapshot) throws -> [CIBranchStatus] {
        guard let repository = repository(snapshot.remoteURL) else { return [] }
        let branch = snapshot.upstream.flatMap { upstream -> String? in
            let parts = upstream.split(separator: "/", maxSplits: 1)
            return parts.count == 2 ? String(parts[1]) : nil
        } ?? snapshot.branch
        let arguments = ["api", "graphql", "--hostname", "github.com", "--raw-field", "query=" + query,
            "--raw-field", "owner=" + repository.owner, "--raw-field", "name=" + repository.name,
            "--raw-field", "ref=refs/heads/" + branch]
        return try decode(GitHubCLI.run(arguments), requiresCurrentBranch: snapshot.upstream != nil)
    }

    static func decode(_ data: Data, requiresCurrentBranch: Bool = false) throws -> [CIBranchStatus] {
        let response = try JSONDecoder().decode(Response.self, from: data)
        if let errors = response.errors, !errors.isEmpty { throw InspectionError.blocked("GitHub CI inspection failed: " + errors.map(\.message).joined(separator: "; ")) }
        guard let repository = response.data?.repository, let defaultBranch = repository.defaultBranchRef else {
            throw InspectionError.blocked("GitHub has no readable default branch. Check repository access and gh authentication.")
        }
        if requiresCurrentBranch, repository.currentBranch == nil {
            throw InspectionError.blocked("The tracked branch is unavailable on GitHub; CI could not be verified.")
        }
        var branches = [defaultBranch]
        if let current = repository.currentBranch, current.name != defaultBranch.name { branches.append(current) }
        return try branches.map { branch in
            guard let target = branch.target, !target.oid.isEmpty else { throw InspectionError.blocked("GitHub did not return a branch commit.") }
            guard target.statusCheckRollup?.contexts.pageInfo.hasNextPage != true else {
                throw InspectionError.blocked("More than 100 CI results exist on \(branch.name); inspection is incomplete.")
            }
            // Reruns replace earlier results with the same provider/workflow/job identity.
            var latest: [String: Context] = [:]
            for context in target.statusCheckRollup?.contexts.nodes ?? [] {
                let identity = [context.__typename, context.checkSuite?.app?.slug ?? "", context.checkSuite?.workflowRun?.workflow.name ?? "",
                    context.checkSuite?.workflowRun?.event ?? "", context.name ?? context.context ?? ""].joined(separator: "\u{1f}")
                if let old = latest[identity] {
                    if old.runNumber > context.runNumber { continue }
                    if old.runNumber == context.runNumber {
                        // A queued rerun has no start date yet; it must supersede the old completion.
                        if old.__typename == "CheckRun", old.status != "COMPLETED", old.startedAt == nil { continue }
                        if context.__typename == "CheckRun", context.status != "COMPLETED", context.startedAt == nil { latest[identity] = context; continue }
                        if old.date > context.date { continue }
                    }
                }
                latest[identity] = context
            }
            let checks = try latest.keys.sorted().map { key -> CICheckStatus in
                let context = latest[key]!
                let name = context.name ?? context.context
                guard let name, !name.isEmpty else { throw InspectionError.blocked("GitHub returned a CI result without a name.") }
                let result: String
                if context.__typename == "CheckRun" {
                    guard let status = context.status else { throw InspectionError.blocked("GitHub returned an incomplete check run.") }
                    result = status == "COMPLETED" ? (context.conclusion ?? "UNKNOWN") : status
                } else if context.__typename == "StatusContext", let state = context.state { result = state }
                else { throw InspectionError.blocked("GitHub returned an unsupported CI result.") }
                let url = (context.detailsUrl ?? context.targetUrl).flatMap(URL.init(string:))
                let trustedPublisher = context.checkSuite?.app?.slug == "github-actions"
                let locations = trustedPublisher ? (context.annotations?.nodes ?? []).compactMap(safeLocation) : []
                return CICheckStatus(name: name, result: result, url: url, workflow: context.checkSuite?.workflowRun?.workflow.name, event: context.checkSuite?.workflowRun?.event, app: context.checkSuite?.app?.slug, locations: locations, locationsTruncated: trustedPublisher && context.annotations?.pageInfo.hasNextPage == true)
            }
            return CIBranchStatus(name: branch.name, sha: target.oid, checks: checks)
        }
    }

    // Read only our fixed metadata protocol; annotation messages and rawDetails are
    // never requested, decoded, cached, or used as finding evidence.
    private static func safeLocation(_ annotation: Annotation) -> CILocation? {
        let prefix = "RepoMan secret scan: "
        guard let title = annotation.title, title.hasPrefix(prefix) else { return nil }
        let rule = String(title.dropFirst(prefix.count))
        guard rule.range(of: #"\A[A-Za-z0-9_-]{1,100}\z"#, options: .regularExpression) != nil,
              let path = annotation.path, !path.isEmpty, path.utf8.count <= 240,
              !path.hasPrefix("/"), !path.contains("\\"), !path.contains(":"),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let line = annotation.location?.start.line, (1...10_000_000).contains(line) else { return nil }
        return CILocation(path: path, line: line, rule: rule)
    }

    private struct Annotations: Decodable { let pageInfo: PageInfo; let nodes: [Annotation] }
    private struct Annotation: Decodable { let path: String?; let title: String?; let location: AnnotationLocation? }
    private struct AnnotationLocation: Decodable { let start: AnnotationPosition }
    private struct AnnotationPosition: Decodable { let line: Int }
    private struct Response: Decodable { let data: Payload?; let errors: [APIError]? }
    private struct APIError: Decodable { let message: String }
    private struct Payload: Decodable { let repository: RemoteRepository? }
    private struct RemoteRepository: Decodable { let defaultBranchRef: Branch?; let currentBranch: Branch? }
    private struct Branch: Decodable { let name: String; let target: Commit? }
    private struct Commit: Decodable { let oid: String; let statusCheckRollup: Rollup? }
    private struct Rollup: Decodable { let contexts: Contexts }
    private struct Contexts: Decodable { let pageInfo: PageInfo; let nodes: [Context] }
    private struct PageInfo: Decodable { let hasNextPage: Bool }
    private struct Context: Decodable {
        let __typename: String
        let name: String?; let context: String?
        let status: String?; let conclusion: String?; let state: String?
        let detailsUrl: String?; let targetUrl: String?
        let startedAt: String?; let createdAt: String?
        let annotations: Annotations?
        let checkSuite: Suite?
        var date: String { startedAt ?? createdAt ?? checkSuite?.createdAt ?? "" }
        var runNumber: Int { checkSuite?.workflowRun?.runNumber ?? 0 }
    }
    private struct Suite: Decodable { let createdAt: String?; let app: App?; let workflowRun: WorkflowRun? }
    private struct App: Decodable { let slug: String? }
    private struct WorkflowRun: Decodable { let runNumber: Int?; let event: String?; let workflow: Workflow }
    private struct Workflow: Decodable { let name: String }
}

/// An explicit native session applies only to GitHub API consumers, never generic helpers.
enum GitHubVault {
    static let variable = "REPOMAN_GITHUB_AGENT_VAULT"
    static let marker = "repoman-native-v1"
    static let placeholder = "repoman_github_proxy_placeholder"
    static let failure = "GitHub Agent Vault access is unavailable. Use the reviewed native session, placeholder and CA; no credential fallback was attempted."
    static let queries = Set([GitHubCI.query, GitHubRepositoryVisibility.query, GitHubTagline.query,
                              GitHubTagline.readmeQuery, RepositoryDependabotChecks.query,
                              OwnerCheckPolicy.treeQuery, OwnerCheckPolicy.blobQuery, ProductionGitHubHead.query]
                             + (1...GitHubRepositoryCountsQuery.batchSize).map { GitHubRepositoryCountsQuery.query(count: $0) })

    static func environment(_ source: [String: String], arguments: [String]) throws -> [String: String]? {
        guard source[variable] != nil || source["INFISICAL_AGENT_VAULT_URL"] != nil else { return nil }
        func reject() throws -> Never { throw InspectionError.blocked(failure) }
        guard source[variable] == marker, source["INFISICAL_AGENT_VAULT_URL"] == "https://app.infisical.com",
              source["GH_TOKEN"] == placeholder, let proxy = source["HTTPS_PROXY"],
              let url = URLComponents(string: proxy), url.scheme == "http", url.host == "127.0.0.1", url.port == 8283,
              url.password?.isEmpty == false, ["", "/"].contains(url.path), url.query == nil, url.fragment == nil,
              source["HTTP_PROXY"] == proxy,
              ["http_proxy", "https_proxy"].allSatisfy({ source[$0] == nil || source[$0] == proxy }),
              ["NO_PROXY", "no_proxy", "ALL_PROXY", "all_proxy"].allSatisfy({ source[$0]?.isEmpty ?? true }),
              let ca = source["SSL_CERT_FILE"], ca.hasPrefix("/"),
              URL(fileURLWithPath: ca).resolvingSymlinksInPath().path == ca,
              let attributes = try? FileManager.default.attributesOfItem(atPath: ca),
              attributes[.type] as? FileAttributeType == .typeRegular,
              ["GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"].allSatisfy({ source[$0]?.isEmpty ?? true }) else { try reject() }
        try validate(arguments)
        // Never let gh consult a user config, stored login, extensions, hooks or inherited diagnostics.
        var result = ["PATH": "/usr/bin:/bin", "GH_TOKEN": placeholder, "GH_CONFIG_DIR": "/var/empty/repoman-agent-vault",
                      "GH_PROMPT_DISABLED": "1", "GH_PAGER": "cat", "GH_NO_UPDATE_NOTIFIER": "1",
                      "GH_NO_EXTENSION_UPDATE_NOTIFIER": "1", "SSL_CERT_FILE": ca,
                      "INFISICAL_AGENT_VAULT_URL": "https://app.infisical.com", variable: marker,
                      "HTTP_PROXY": proxy, "HTTPS_PROXY": proxy, "http_proxy": proxy, "https_proxy": proxy,
                      "NO_PROXY": "", "no_proxy": ""]
        if let home = source["HOME"] { result["HOME"] = home }
        return result
    }

    static func validate(_ arguments: [String]) throws {
        func reject() throws -> Never { throw InspectionError.blocked(failure) }
        guard arguments.first == "api" else { try reject() }
        var endpoint: String?, host: String?, method: String?, query: String?
        var fields: [String] = []
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            if ["--hostname", "--method", "--raw-field", "-f", "-H"].contains(argument) {
                guard index + 1 < arguments.count else { try reject() }
                let value = arguments[index + 1]
                switch argument {
                case "--hostname":
                    guard host == nil else { try reject() }; host = value
                case "--method":
                    guard method == nil else { try reject() }; method = value
                case "-H":
                    guard ["Accept: application/vnd.github+json", "X-GitHub-Api-Version: 2026-03-10"].contains(value) else { try reject() }
                default:
                    let field = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    guard field.count == 2 else { try reject() }
                    if field[0] == "query" {
                        guard query == nil, queries.contains(String(field[1])) else { try reject() }
                        query = String(field[1])
                    } else {
                        guard CheckSupport.matches(String(field[0]), #"^(?:owner[0-9]*|name[0-9]*|ref|path|cursor)$"#) else { try reject() }
                        fields.append(value)
                    }
                }
                index += 2
            } else {
                guard !argument.hasPrefix("-"), endpoint == nil else { try reject() }
                endpoint = argument; index += 1
            }
        }
        guard host == "github.com", let endpoint else { try reject() }
        if endpoint == "graphql" {
            guard query != nil, method == nil || method == "POST" else { try reject() }
            if query == ProductionGitHubHead.query {
                guard fields.count == 2,
                      fields.filter({ CheckSupport.matches($0, #"\Aowner=[A-Za-z0-9-]{1,39}\z"#) }).count == 1,
                      fields.filter({ CheckSupport.matches($0, #"\Aname=[A-Za-z0-9_.-]{1,100}\z"#) && !["name=.", "name=.."].contains($0) }).count == 1 else { try reject() }
            }
            if query == OwnerCheckPolicy.treeQuery || query == OwnerCheckPolicy.blobQuery {
                let ownerFields = fields.filter { CheckSupport.matches($0, #"\Aowner=[A-Za-z0-9-]{1,39}\z"#) }
                let refs = fields.filter { CheckSupport.matches($0, #"\Aref=[0-9a-f]{40}:\.repoman\.json\z"#) }
                let expectedRefs = query == OwnerCheckPolicy.blobQuery ? 1 : 0
                guard ownerFields.count == 1, refs.count == expectedRefs, fields.count == 1 + expectedRefs else { try reject() }
            }
        } else {
            let path = endpoint.hasPrefix("/") ? String(endpoint.dropFirst()) : endpoint
            guard query == nil, method == nil || method == "GET",
                  !arguments.contains("-f"), !arguments.contains("--raw-field"),
                  CheckSupport.matches(path, #"\A(?:repos/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/actions/(?:permissions(?:/selected-actions)?|runs/[1-9][0-9]{0,17}(?:/attempts/[1-9][0-9]{0,2}/jobs)?))?|advisories/GHSA-[A-Za-z0-9-]+)\z"#),
                  !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { try reject() }
        }
    }

    static func sanitize(_ data: Data, partial: Bool) throws -> Data {
        guard var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              !partial || object["data"] is [String: Any] else { throw InspectionError.blocked(failure) }
        if let errors = object["errors"] {
            guard let errors = errors as? [Any] else { throw InspectionError.blocked(failure) }
            object = ["data": object["data"] ?? NSNull(),
                      "errors": errors.isEmpty ? [] : [["message": "GitHub request failed; provider details withheld."]]]
        }
        let result = try JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes)
        guard result.count < 2_097_152 else { throw InspectionError.blocked(failure) }
        return result
    }
}

/// GUI launches often have a minimal PATH. Existing operator login remains outside explicit Vault mode.
enum GitHubCLI {
    static func executable() throws -> URL {
        let directories = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let paths = directories.map { $0 + "/gh" } + ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]
        guard let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw InspectionError.blocked("GitHub CLI was not found. Install gh and run gh auth login to inspect CI.")
        }
        return URL(fileURLWithPath: path)
    }
    static func run(_ arguments: [String], executable configured: URL? = nil, timeout: TimeInterval = 15,
                    allowPartialOutput: Bool = false, standardInput: FileHandle? = nil,
                    environment suppliedEnvironment: [String: String]? = nil,
                    githubAuthentication: Bool? = nil) throws -> Data {
        let process = Process()
        process.arguments = arguments
        // Do not let the selected repository's gh configuration or hooks affect inspection.
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        var environment = suppliedEnvironment ?? ProcessInfo.processInfo.environment
        let nativeEnvironment = try (githubAuthentication ?? (configured == nil))
            ? GitHubVault.environment(environment, arguments: arguments) : nil
        if let nativeEnvironment { environment = nativeEnvironment }
        process.executableURL = try configured ?? executable()
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_PAGER"] = "cat"
        environment["GH_DEBUG"] = nil
        process.environment = environment
        if let standardInput { process.standardInput = standardInput }
        else if nativeEnvironment != nil { process.standardInput = FileHandle.nullDevice }
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output; process.standardError = errors
        try process.run()
        let state = Capture()
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler {
            guard process.isRunning else { return }
            state.markTimedOut()
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        timer.resume()
        let group = DispatchGroup()
        group.enter()
        Thread.detachNewThread {
            state.error = drain(errors.fileHandleForReading)
            group.leave()
        }
        let data = drain(output.fileHandleForReading)
        process.waitUntilExit(); group.wait(); timer.cancel()
        if state.timedOut { throw InspectionError.blocked("GitHub CI inspection timed out. Try refreshing again.") }
        guard process.terminationStatus == 0 || (allowPartialOutput && !data.isEmpty) else {
            if nativeEnvironment != nil { throw InspectionError.blocked(GitHubVault.failure) }
            let message = String(decoding: state.error.prefix(2048), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw InspectionError.blocked("GitHub CI inspection failed. Check gh authentication, repository access, and API limits. \(message)")
        }
        guard data.count < 2_097_152 else { throw InspectionError.blocked("GitHub CI response exceeded the inspection limit.") }
        return try nativeEnvironment == nil ? data : GitHubVault.sanitize(data, partial: process.terminationStatus != 0)
    }
    private static func drain(_ handle: FileHandle) -> Data {
        var data = Data()
        while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
            if data.count < 2_097_152 { data.append(chunk.prefix(2_097_152 - data.count)) }
        }
        return data
    }
    private final class Capture: @unchecked Sendable {
        private let lock = NSLock()
        private var didTimeOut = false
        // Written by the drain task and read only after DispatchGroup.wait().
        var error = Data()
        var timedOut: Bool { lock.lock(); defer { lock.unlock() }; return didTimeOut }
        func markTimedOut() { lock.lock(); defer { lock.unlock() }; didTimeOut = true }
    }
}

actor InspectionRemoteValue<Value: Sendable> {
    private var task: Task<Value, Error>?
    func value(load: @escaping @Sendable () async throws -> Value) async throws -> Value {
        if let task { return try await task.value }
        let fresh = Task { try await load() }; task = fresh
        return try await fresh.value
    }
}

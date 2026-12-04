import Foundation
import CoreFoundation

private let deliveryWorkflow = ".github/workflows/production-delivery.yml"
private let sharedDelivery = "tsilva/.github/" + deliveryWorkflow
private let sharedDirectory = ".github/actions/production-delivery"
private let deliveryManifest = ".github/scripts/production-delivery.json"
private let workflowPathPattern = #"\A\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml\z"#

private func fullCommit(_ value: String) -> Bool {
    CheckSupport.matches(value, #"\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z"#)
}

private func productionKey(_ value: String) -> Bool {
    CheckSupport.matches(value, #"\A[A-Za-z_][A-Za-z0-9_]{0,255}\z"#)
}

private func boolean(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
}

private func deliveryError(_ reason: String) -> InspectionError { .blocked(reason) }

struct VercelProductionProject: Sendable {
    struct Variable: Decodable, Sendable {
        let key: String
        let target: [String]
        let scoped: Bool
        let type: String?
        let visibility: String?
    }
    struct Target: Decodable, Sendable {
        let id: String?
        let projectId: String?
        let readyState: String?
        let aliasAssigned: Bool?
        let prebuilt: Bool?
        let createdAt: Int64?
        let prebuiltCommit: String?
        let prebuiltRun: String?
        let prebuiltRunAttempt: String?
    }
    let teamID: String
    let root: String?
    let unlinked: Bool
    let variables: [Variable]?
    let requireSeparateValues: Bool?
    let target: Target?

    static func decode(_ row: [String: Any], scope: String?) throws -> Self {
        guard let scope, WebsiteDomainInventory.identifier(scope), row["accountId"] as? String == scope else {
            throw deliveryError("The Vercel reader did not verify the project and team binding.")
        }
        let root = (row["rootDirectory"] is NSNull) ? "." : (row["rootDirectory"] as? String).flatMap {
            CheckSupport.matches($0, #"\A[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*\z"#)
                && !$0.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) ? $0 : nil
        }
        func decode<T: Decodable>(_ key: String, as type: T.Type) -> T? {
            guard let raw = row[key], JSONSerialization.isValidJSONObject(raw),
                  let data = try? JSONSerialization.data(withJSONObject: raw) else { return nil }
            return try? JSONDecoder().decode(type, from: data)
        }
        let variables = decode("env", as: [Variable].self).flatMap { variables in
            variables.count <= 1024 && variables.allSatisfy {
                productionKey($0.key) && $0.target.contains("production")
                    && Set($0.target).isSubset(of: ["production", "preview", "development"])
                    && Set($0.target).count == $0.target.count
            } ? variables : nil
        }
        return Self(teamID: scope, root: root, unlinked: row["link"] is NSNull, variables: variables,
                    requireSeparateValues: boolean(row["requireSeparateValues"]), target: decode("productionTarget", as: Target.self))
    }
}

struct ProductionGitHubHead: Sendable {
    let identity: String
    let databaseID: Int64
    let branch: String
    let sha: String

    static let query = """
    query($owner: String!, $name: String!) {
      repository(owner: $owner, name: $name) {
        nameWithOwner databaseId
        defaultBranchRef { name target { oid } }
      }
    }
    """

    static func load(_ repo: GitHubCI.Repository) throws -> Self {
        do {
            let bytes = try GitHubCLI.run(["api", "graphql", "--hostname", "github.com", "--raw-field", "query=" + query,
                "--raw-field", "owner=" + repo.owner, "--raw-field", "name=" + repo.name])
            let response = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
            guard response?["errors"] == nil,
                  let data = response?["data"] as? [String: Any], let item = data["repository"] as? [String: Any],
                  let name = item["nameWithOwner"] as? String, name.lowercased() == (repo.owner + "/" + repo.name).lowercased(),
                  let id = item["databaseId"] as? Int64, id > 0,
                  let branch = item["defaultBranchRef"] as? [String: Any], let branchName = branch["name"] as? String,
                  let target = branch["target"] as? [String: Any], let sha = target["oid"] as? String, fullCommit(sha) else {
                throw deliveryError("GitHub did not identify one published default-branch commit.")
            }
            return Self(identity: name, databaseID: id, branch: branchName, sha: sha)
        } catch { throw deliveryError("GitHub published default-branch metadata is unavailable or ambiguous.") }
    }
}

private struct DeliveryTree: Sendable {
    let root: URL
    let sha: String

    func read(_ path: String) throws -> String? {
        let tree = try git(["ls-tree", "-z", sha, "--", ":(literal)" + path])
        if tree.isEmpty { return nil }
        let entry = String(decoding: tree, as: UTF8.self).split(separator: "\t", maxSplits: 1)
        guard entry.count == 2, entry[1] == path + "\0",
              CheckSupport.matches(String(entry[0]), #"\A(?:100644|100755) blob (?:[a-f0-9]{40}|[a-f0-9]{64})\z"#) else {
            throw deliveryError("Expected a regular file in the published delivery tree.")
        }
        let bytes = try git(["show", sha + ":" + path])
        guard let source = String(data: bytes, encoding: .utf8) else {
            throw deliveryError("A published delivery file was not readable as UTF-8.")
        }
        return source
    }

    func isDirectory(_ path: String) throws -> Bool {
        let output = try git(["ls-tree", "-z", sha, "--", ":(literal)" + path])
        let fields = String(decoding: output, as: UTF8.self).split(separator: "\t", maxSplits: 1)
        return fields.count == 2 && fields[1] == path + "\0"
            && CheckSupport.matches(String(fields[0]), #"\A040000 tree (?:[a-f0-9]{40}|[a-f0-9]{64})\z"#)
    }

    func deliveryWorkflowPaths() throws -> [String] {
        let paths = try git(["grep", "-i", "-I", "-F", "-l", "-z", "-e", sharedDelivery + "@",
                             "-e", "production_delivery.py sync", sha, "--", ".github/workflows"], codes: [0, 1])
        guard let source = String(data: paths, encoding: .utf8) else {
            throw deliveryError("Invalid published workflow paths.")
        }
        let prefix = sha + ":"
        let workflows = source.split(separator: "\0").compactMap {
            $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil
        }
        guard workflows.count <= 64 else { throw deliveryError("Too many published workflows to verify delivery.") }
        return Set(workflows.filter { CheckSupport.matches($0, workflowPathPattern) }).union([deliveryWorkflow]).sorted()
    }

    private func git(_ arguments: [String], codes: Set<Int32> = [0]) throws -> Data {
        guard fullCommit(sha) else { throw deliveryError("Invalid published delivery revision.") }
        do {
            return try GitRunner.run(["--no-optional-locks", "-c", "core.fsmonitor=false"] + arguments, at: root,
                timeout: 10, successfulExitCodes: codes, maximumOutputBytes: 524_288,
                environmentOverrides: ["GIT_NO_REPLACE_OBJECTS": "1", "GIT_NO_LAZY_FETCH": "1"])
        } catch { throw deliveryError("The exact published delivery revision is unavailable locally. Refresh Git refs and objects.") }
    }

    static func shared(_ sha: String, beside repository: URL) throws -> Self {
        let ownerRepository = repository.deletingLastPathComponent().appendingPathComponent(".github", isDirectory: true)
        guard let root = try? GitRunner.text(["rev-parse", "--show-toplevel"], at: ownerRepository),
              URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath() == ownerRepository.standardizedFileURL.resolvingSymlinksInPath(),
              let remote = try? GitRunner.text(["config", "--get", "remote.origin.url"], at: ownerRepository),
              let repo = GitHubCI.repository(remote), repo.owner.lowercased() == "tsilva", repo.name == ".github" else {
            throw deliveryError("The pinned trusted workflow needs a local checkout of tsilva/.github beside this repository.")
        }
        return Self(root: ownerRepository, sha: sha)
    }
}

struct ProductionKeyAllowlist: Sendable {
    enum Kind: String, Decodable, Sendable { case config, secret }
    let keys: [String: Kind]
    let destination: String
    let projectID: String?
    let teamID: String?
    var providerBindings: [String: Kind] = [:]

    mutating func addDocumentedBindings(_ examples: Any?) throws {
        guard let examples, let projectID else { return }
        guard let projects = examples as? [String: Any] else {
            throw deliveryError("Invalid published Production variable exceptions.")
        }
        guard let project = projects[projectID] else { return }
        guard let entries = project as? [String: [String: String]], entries.count <= 128 else {
            throw deliveryError("Invalid published Production variable exceptions.")
        }
        for (key, entry) in entries {
            guard productionKey(key), keys[key] == nil,
                  Set(entry.keys) == ["type", "source", "ownerApproval"],
                  let type = entry["type"].flatMap(Kind.init(rawValue:)),
                  let source = entry["source"], (3...256).contains(source.count),
                  !source.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  let approval = entry["ownerApproval"].flatMap(URLComponents.init(string:)),
                  approval.scheme == "https", approval.host == "github.com", approval.user == nil,
                  approval.password == nil, approval.query == nil, approval.fragment == nil,
                  CheckSupport.matches(approval.path, #"\A/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/(?:issues/[1-9][0-9]*|pull/[1-9][0-9]*|commit/[a-f0-9]{40}|blob/[a-f0-9]{40}/[A-Za-z0-9_./-]+)\z"#) else {
                throw deliveryError("A published Production variable exception lacks exact scope, type, source or owner approval.")
            }
            providerBindings[key] = type
        }
    }

    static func parse(_ row: [String: Any], head: ProductionGitHubHead) throws -> Self {
        guard row["repository"] as? String == head.identity, row["githubRepositoryId"] as? Int64 == head.databaseID,
              let names = row["secretNames"] as? [String], let config = row["configNames"] as? [String],
              names.count <= 1024, Set(names).count == names.count, Set(config).count == config.count,
              names.allSatisfy(productionKey), Set(config).isSubset(of: Set(names)),
              let destination = row["destination"] as? String, ["vercel", "cloudflare-worker"].contains(destination) else {
            throw deliveryError("The published delivery allowlist has invalid keys, classification, destination or caller identity.")
        }
        if !names.isEmpty {
            let identifier = #"\A[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\z"#
            guard let identity = row["identityId"] as? String, CheckSupport.matches(identity, identifier),
                  let project = row["infisicalProjectId"] as? String, CheckSupport.matches(project, identifier) else {
                throw deliveryError("The nonempty allowlist needs fixed Infisical reader and vault identifiers.")
            }
        }
        if let paths = row["secretPaths"] {
            guard let folders = paths as? [String: String], Set(folders.keys).isSubset(of: Set(names)),
                  folders.values.allSatisfy({ CheckSupport.matches($0, #"\A/(?:[A-Za-z0-9_-]+(?:/[A-Za-z0-9_-]+)*)?\z"#) }) else {
                throw deliveryError("The published delivery allowlist contains invalid source folder metadata.")
            }
        }
        let project = row["vercelProjectId"] as? String, team = row["vercelTeamId"] as? String
        if destination == "vercel" {
            guard let project, CheckSupport.matches(project, #"\Aprj_[A-Za-z0-9]{1,124}\z"#),
                  let team, CheckSupport.matches(team, #"\Ateam_[A-Za-z0-9]{1,123}\z"#) else {
                throw deliveryError("The published allowlist lacks an exact Vercel project or team ID.")
            }
        }
        let publicNames = Set(config)
        return Self(keys: Dictionary(uniqueKeysWithValues: names.map { ($0, publicNames.contains($0) ? .config : .secret) }),
                    destination: destination, projectID: project, teamID: team)
    }
}

private struct PublishedDelivery: Sendable {
    let head: ProductionGitHubHead
    let tree: DeliveryTree
    let workflowPath: String?
    let declaredProjectID: String?
    let localAllowlist: ProductionKeyAllowlist?
    let allowlist: ProductionKeyAllowlist?
    let findings: [String]
    let limitation: String?

    var appAllowlist: ProductionKeyAllowlist? { allowlist ?? localAllowlist }
    var expectedProjectID: String? { appAllowlist?.projectID ?? declaredProjectID }

    static func load(_ repository: GitHubCI.Repository, root: URL) throws -> Self {
        let head = try ProductionGitHubHead.load(repository)
        let tree = DeliveryTree(root: root, sha: head.sha)
        let manifest = try tree.read(RepoManManifest.path).map { try RepoManManifest.object(Data($0.utf8)) }
        let publishedID = manifest?["vercel-project-id"] as? String
        var local = try object(tree.read(deliveryManifest)).flatMap { try? ProductionKeyAllowlist.parse($0, head: head) }
        try local?.addDocumentedBindings(manifest?["productionVariableExceptions"])

        var path: String?
        func result(_ allowlist: ProductionKeyAllowlist? = nil, findings: [String] = [], limitation: String? = nil) -> Self {
            Self(head: head, tree: tree, workflowPath: path, declaredProjectID: publishedID,
                 localAllowlist: local, allowlist: allowlist, findings: findings, limitation: limitation)
        }
        do {
            let candidates = try tree.deliveryWorkflowPaths().compactMap { path -> (String, String)? in
                guard let source = try tree.read(path),
                      path == deliveryWorkflow || source.localizedCaseInsensitiveContains(sharedDelivery + "@")
                        || source.contains("production_delivery.py sync") else { return nil }
                return (path, source)
            }
            guard !candidates.isEmpty else { return result() }
            guard candidates.count == 1, let (selectedPath, workflow) = candidates.first else {
                return result(limitation: "Multiple published workflows appear to manage Production delivery.")
            }
            path = selectedPath
            let jobs = try DeliveryWorkflow.jobs(workflow)
            let refs = jobs.filter { $0.uses?.lowercased().hasPrefix(sharedDelivery.lowercased() + "@") == true }
            guard !refs.isEmpty else {
                if local?.keys.isEmpty == true {
                    return result()
                }
                return result(findings: ["The published delivery workflow does not call the approved reusable Infisical delivery workflow."])
            }
            let revisions = Set(refs.compactMap { $0.uses?.split(separator: "@").last.map(String.init) })
            guard !revisions.isEmpty, revisions.allSatisfy({ CheckSupport.matches($0, #"\A[a-f0-9]{40}\z"#) }) else {
                return result(findings: ["The approved reusable Infisical delivery workflow must use an immutable full commit pin."])
            }
            guard revisions.count == 1, let revision = revisions.first else {
                return result(limitation: "The published workflow uses multiple trusted delivery revisions.")
            }
            let topLevel = try DeliveryWorkflow.fields(WorkflowInspection.lines(workflow), "permissions")
            var findings: [String] = []
            if topLevel["id-token"] == "write" || jobs.contains(where: {
                $0.permissions["id-token"] == "write" && !refs.map(\.name).contains($0.name)
            }) {
                findings.append("The published workflow grants OIDC outside the trusted delivery caller job.")
            }
            if refs.contains(where: { $0.permissions["id-token"] != "write" || $0.inheritsSecrets }) {
                findings.append("The trusted delivery caller must grant job-scoped OIDC and explicitly pass only its required secret inputs.")
            }
            let shared = try DeliveryTree.shared(revision, beside: root)
            guard let reusable = try shared.read(deliveryWorkflow),
                  let script = try shared.read(sharedDirectory + "/production_delivery.py"),
                  let map = try object(shared.read(sharedDirectory + "/apps.json")) else {
                return result(findings: findings, limitation: "The pinned revision lacks the trusted workflow, implementation or caller allowlist.")
            }
            guard DeliveryWorkflow.trusted(reusable, script: script) else {
                return result(findings: findings, limitation: "The pinned revision did not match the supported Production OIDC and allowlist contract.")
            }
            guard let row = map[String(head.databaseID)] as? [String: Any] else {
                return result(findings: findings + ["The pinned shared allowlist has no entry for the published GitHub repository ID."])
            }
            var allowlist = try ProductionKeyAllowlist.parse(row, head: head)
            try allowlist.addDocumentedBindings(manifest?["productionVariableExceptions"])
            if let local, local.projectID != allowlist.projectID || local.teamID != allowlist.teamID {
                return result(findings: findings, limitation: "Published Vercel project declarations conflict with the pinned delivery mapping.")
            }
            if publishedID != nil && allowlist.destination == "vercel" && publishedID != allowlist.projectID {
                return result(findings: findings, limitation: "The published RepoMan Vercel identity conflicts with the pinned delivery mapping.")
            }
            if head.identity == "tsilva/reshoot", head.databaseID == 1317499522,
               let documentation = try shared.read(sharedDirectory + "/README.md"),
               documentation.contains("an explicitly approved exception"),
               documentation.contains("native Clerk/Vercel integration owns `CLERK_SECRET_KEY` and"),
               documentation.contains("`NEXT_PUBLIC_CLERK_PUBLISHABLE_KEY`") {
                allowlist.providerBindings["CLERK_SECRET_KEY"] = .secret
                allowlist.providerBindings["NEXT_PUBLIC_CLERK_PUBLISHABLE_KEY"] = .config
            }
            return result(allowlist, findings: findings)
        } catch {
            // Parser and Git failures never echo workflow contents or provider messages.
            return result(limitation: "The published workflow or pinned delivery mapping could not be verified. Check workflow syntax and the exact local tsilva/.github commit.")
        }
    }

    static func object(_ source: String?) throws -> [String: Any]? {
        guard let source else { return nil }
        let data = Data(source.utf8)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw deliveryError("Invalid published delivery JSON.")
        }
        try RepoManManifest.rejectDuplicateKeys(data)
        return object
    }
}

private enum DeliveryWorkflow {
    struct Job {
        let name: String
        let displayName: String?
        let uses: String?
        let permissions: [String: String]
        let inheritsSecrets: Bool
    }

    static func fields(_ lines: [WorkflowInspection.Line], _ name: String) throws -> [String: String] {
        let indices = direct(lines).filter { lines[$0].field == name }
        guard indices.count <= 1 else { throw deliveryError("Ambiguous workflow YAML fields.") }
        guard let index = indices.first else { return [:] }
        if lines[index].value == "{}" { return [:] }
        guard lines[index].value.isEmpty else { throw deliveryError("Unsupported workflow YAML fields.") }
        let entries = WorkflowInspection.block(lines, index)
        var result: [String: String] = [:]
        for field in direct(entries).map({ entries[$0] }) {
            guard result[field.field] == nil, let value = InspectionConfig.scalar(field.value) else {
                throw deliveryError("Ambiguous workflow YAML mapping.")
            }
            result[field.field] = value
        }
        return result
    }

    static func jobs(_ source: String) throws -> [Job] {
        let lines = try WorkflowInspection.lines(source)
        let jobBlocks = direct(lines).filter { lines[$0].field == "jobs" }
        guard jobBlocks.count == 1, let index = jobBlocks.first, !WorkflowInspection.events(lines).isEmpty else {
            throw deliveryError("Unsupported published workflow structure.")
        }
        let block = WorkflowInspection.block(lines, index)
        var seen = Set<String>()
        return try direct(block).map { index in
            let name = block[index].field
            guard block[index].value.isEmpty, seen.insert(name).inserted else { throw deliveryError("Ambiguous workflow jobs.") }
            let body = WorkflowInspection.block(block, index)
            let uses = direct(body).filter { body[$0].field == "uses" }
            let secrets = direct(body).filter { body[$0].field == "secrets" }
            let labels = direct(body).filter { body[$0].field == "name" }
            guard uses.count <= 1, secrets.count <= 1, labels.count <= 1 else { throw deliveryError("Ambiguous workflow job settings.") }
            let displayName = labels.isEmpty ? name : labels.first.flatMap { InspectionConfig.scalar(body[$0].value) }
            return Job(name: name, displayName: displayName.flatMap { $0.contains("${{") ? nil : $0 },
                       uses: uses.first.flatMap { InspectionConfig.scalar(body[$0].value) },
                       permissions: try fields(body, "permissions"), inheritsSecrets: secrets.first.map { body[$0].value == "inherit" } == true)
        }
    }

    static func trusted(_ workflow: String, script: String) -> Bool {
        guard let lines = try? WorkflowInspection.lines(workflow), WorkflowInspection.events(lines) == ["workflow_call"],
              let jobs = try? jobs(workflow), jobs.count == 1,
              let permissions = try? fields(lines, "permissions"),
              permissions["id-token"] == "write" || jobs.first?.permissions["id-token"] == "write",
              CheckSupport.matches(workflow, #"(?m)^    environment:\s*(?:Production$|\n      name: Production$)"#),
              workflow.contains("ACTIONS_ID_TOKEN_REQUEST_URL"), workflow.contains("job_workflow_ref"),
              workflow.contains("trusted-delivery/.github/actions/production-delivery/production_delivery.py sync"),
              script.contains("/api/v1/auth/jwt-auth/login"), script.contains("config[\"secretNames\"]"),
              script.contains("GITHUB_REPOSITORY_ID"), script.contains("SHARED_DELIVERY_REVISION"),
              script.contains("apps.json"), script.contains("\"prod\"") else { return false }
        return true
    }

    private static func direct(_ lines: [WorkflowInspection.Line]) -> [Int] {
        guard let indent = lines.first?.indent else { return [] }
        return lines.indices.filter { lines[$0].indent == indent }
    }
}

enum RepositoryProductionDeliveryChecks {
    static let workflowID = "production.delivery"
    static let variablesID = "production.vercelVariables"
    static let separationID = "production.vercelSeparation"
    static let gitID = "production.vercelGit"
    static let provenanceID = "production.vercelProvenance"
    static let ids: Set<String> = [workflowID, variablesID, separationID, gitID, provenanceID]

    static let inventory = WebsiteInventoryCache()

    static func checks() -> [RepositoryCheck] {
        let catalog = [
            (workflowID, "Published Production secret delivery", "lock.shield"),
            (variablesID, "Vercel Production variable coverage", "key"),
            (separationID, "Vercel Require Separate Values", "rectangle.split.2x1"),
            (gitID, "Published Vercel automatic Git deployments", "arrow.triangle.branch"),
            (provenanceID, "Live Vercel Production build provenance", "shippingbox")
        ]
        return catalog.map { id, title, symbol in
            RepositoryCheck(id: id, title: title, category: .ci, symbol: symbol, validityPeriod: 300, evaluate: { context in
                do {
                    let facts = try await context.productionDelivery.value { try await ProductionDeliveryInspection.load(context) }
                    return await evaluate(id, title: title, symbol: symbol, facts: facts, context: context)
                } catch {
                    return .unavailable("Production delivery identity or provider metadata could not be inspected.")
                }
            })
        }
    }

    private static func evaluate(_ id: String, title: String, symbol: String, facts: ProductionDeliveryInspection,
                                 context: RepositoryInspectionContext) async -> RepositoryCheckResult {
        func finding(_ subject: String, _ detail: String) -> RepositoryFinding {
            CheckSupport.finding(context, id, subject, title, detail, .ci, symbol)
        }
        let published = facts.published
        if id == workflowID {
            guard let published else {
                if facts.hasDeliveryConfiguration || facts.repository != nil {
                    return .unavailable("The published default-branch workflow and allowlist could not be read.")
                }
                return .notApplicable("No GitHub repository or Production delivery declaration was identified.")
            }
            if published.workflowPath == nil {
                if let limitation = published.limitation { return .unavailable(limitation) }
                if !facts.projects.isEmpty || facts.hasDeliveryConfiguration {
                    return .findings([finding(deliveryWorkflow, "No supported Production delivery entry workflow exists at this path on GitHub’s default branch.")])
                }
                if let reason = facts.inventoryProblem { return .unavailable(reason) }
                return .notApplicable("No Production delivery declaration or matching Vercel project was identified.")
            }
            let errors = published.findings
            let findings = errors.isEmpty ? [] : [finding(published.workflowPath ?? deliveryWorkflow, errors.joined(separator: " "))]
            if let limitation = published.limitation { return .partial(findings, limitation) }
            if findings.isEmpty, published.allowlist == nil, published.localAllowlist?.keys.isEmpty == true {
                return .notApplicable("The published delivery manifest declares zero Infisical source keys.")
            }
            return .findings(findings)
        }
        guard !facts.projects.isEmpty else {
            if let reason = facts.inventoryProblem { return .unavailable(reason) }
            return .notApplicable("No matching Vercel project was identified.")
        }

        var findings: [RepositoryFinding] = []
        var reasons: Set<String> = []
        if let reason = facts.inventoryProblem { reasons.insert(reason) }
        for project in facts.projects {
            guard let metadata = project.delivery else {
                reasons.insert("Vercel project delivery metadata is unavailable.")
                continue
            }
            switch id {
            case variablesID:
                guard let allowlist = published?.appAllowlist, allowlist.destination == "vercel",
                      allowlist.projectID == project.id, allowlist.teamID == metadata.teamID,
                      let variables = metadata.variables else {
                    reasons.insert("The exact project needs both published key classifications and a complete Vercel project variable metadata list.")
                    continue
                }
                let inspection = variableDrift(variables, allowlist: allowlist)
                findings += inspection.drift.map { key, detail in finding(project.id + "/" + key, detail) }
                if inspection.incomplete {
                    reasons.insert("Vercel omitted or returned ambiguous Production variable classification or scope metadata.")
                }
                let exceptions = Set(variables.map(\.key)).intersection(Set(allowlist.providerBindings.keys))
                for key in exceptions {
                    context.recordException(checkID: id, subject: project.id + "/" + key,
                        reason: "Documented provider-managed Production binding. Its type and target scope were evaluated.")
                }
            case separationID:
                switch metadata.requireSeparateValues {
                case true?: break
                case false?: findings.append(finding(project.id, "The Vercel team has Require Separate Values disabled."))
                case nil: reasons.insert("The selected Vercel reader did not expose the team’s Require Separate Values setting.")
                }
            case gitID:
                if metadata.unlinked { continue }
                guard let published, let root = metadata.root else {
                    reasons.insert("The current Vercel project root or exact published Git configuration is unavailable.")
                    continue
                }
                do {
                    if try !automaticGitDisabled(published.tree, root: root) {
                        if project.repository == nil {
                            reasons.insert("Vercel did not confirm whether the explicitly identified project is linked to Git.")
                        } else {
                            findings.append(finding(project.id, "The published Vercel configuration for this linked project does not disable automatic Git deployments for all branches."))
                        }
                    }
                } catch {
                    reasons.insert("The Vercel Git configuration in the exact published project root is unreadable or ambiguous.")
                }
            case provenanceID:
                guard let live = metadata.target, live.projectId == nil || live.projectId == project.id,
                      let targetID = live.id, CheckSupport.matches(targetID, #"\Adpl_[A-Za-z0-9]{1,124}\z"#),
                      live.readyState == "READY", live.aliasAssigned == true else {
                    reasons.insert("The Vercel reader did not identify one READY, alias-assigned Production target for the exact project.")
                    continue
                }
                let evidence: VercelProductionProject.Target
                do {
                    if live.prebuilt != nil {
                        evidence = live
                    } else {
                        evidence = try WebsiteDomainInventory.productionDeployment(project: project.id, currentTarget: live)
                    }
                } catch {
                    reasons.insert("The selected Vercel reader could not confirm details for the current Production deployment.")
                    continue
                }
                if evidence.prebuilt == false {
                    findings.append(finding(project.id, "Vercel built the current Production deployment from source (\(targetID))."))
                    continue
                }
                guard let published, evidence.prebuilt == true,
                      await ProductionActionsEvidence.verify(evidence, head: published.head, root: context.snapshot.url) else {
                    reasons.insert("The live target needs explicit prebuilt metadata and corroborating GitHub Actions build and upload evidence for its exact commit.")
                    continue
                }
            default: break
            }
        }
        if !reasons.isEmpty { return .partial(findings, reasons.sorted().joined(separator: " ")) }
        return .findings(findings)
    }

    static func variableDrift(_ rows: [VercelProductionProject.Variable], allowlist: ProductionKeyAllowlist)
        -> (drift: [(String, String)], incomplete: Bool) {
        let groups = Dictionary(grouping: rows, by: \.key)
        let expected = allowlist.keys.merging(allowlist.providerBindings) { managed, _ in managed }
        var drift: [(String, String)] = []
        var incomplete = false
        for key in Set(expected.keys).union(groups.keys).sorted() {
            let entries = groups[key] ?? []
            guard let kind = expected[key] else {
                drift.append((key, "Production variable is outside the published delivery allowlist and documented provider bindings."))
                continue
            }
            guard entries.count == 1, let row = entries.first, !row.scoped else {
                if entries.isEmpty {
                    drift.append((key, "The published Production variable is missing from project metadata."))
                } else { incomplete = true }
                continue
            }
            if kind == .secret && row.target != ["production"] {
                drift.append((key, "Private variable targets Production and another environment in the same Vercel binding."))
            }
            let observed: ProductionKeyAllowlist.Kind?
            switch (row.type, row.visibility) {
            case ("sensitive", nil), ("sensitive", "secret"): observed = .secret
            case ("encrypted", "config"), ("plain", "config"), ("system", "config"): observed = .config
            case ("encrypted", nil), ("plain", nil), ("system", nil), ("secret", nil): observed = nil
            default: observed = nil
            }
            if let observed {
                if observed != kind {
                    drift.append((key, "Production variable should be classified as \(kind.rawValue.capitalized)."))
                }
            } else if kind == .secret && row.type.map({ ["encrypted", "plain", "system"].contains($0) }) == true && row.visibility == nil {
                drift.append((key, "Private Production variable is not stored as a Vercel Secret."))
            } else { incomplete = true }
        }
        // Coalesce evidence for an individual key into the shared finding identity.
        let details = Dictionary(grouping: drift, by: { $0.0 })
        return (details.keys.sorted().map { key in (key, (details[key] ?? []).map { $0.1 }.joined(separator: " ")) }, incomplete)
    }

    private static func automaticGitDisabled(_ tree: DeliveryTree, root: String) throws -> Bool {
        let prefix = root == "." ? "" : root + "/"
        guard try root == "." || tree.isDirectory(root) else {
            throw deliveryError("The Vercel project root is absent or not a directory in the published tree.")
        }
        guard try tree.read(prefix + "vercel.ts") == nil else {
            throw deliveryError("Programmatic Vercel configuration requires review.")
        }
        guard let config = try PublishedDelivery.object(tree.read(prefix + "vercel.json")) else { return false }
        let git = config["git"] as? [String: Any]
        let github = config["github"] as? [String: Any]
        guard config["git"] == nil || git != nil, config["github"] == nil || github != nil else {
            throw deliveryError("Invalid Vercel Git settings.")
        }
        let legacy = boolean(github?["enabled"])
        if github?["enabled"] != nil && legacy == nil { throw deliveryError("Unsupported Vercel github.enabled.") }
        if let raw = git?["deploymentEnabled"] {
            if let flag = boolean(raw) {
                guard legacy == nil || legacy == flag else { throw deliveryError("Conflicting Vercel Git settings.") }
                return !flag
            }
            if let rules = raw as? [String: Any], rules.values.allSatisfy({ boolean($0) != nil }) {
                guard legacy != false else { throw deliveryError("Conflicting Vercel Git settings.") }
                return boolean(rules["**"]) == false && rules.values.allSatisfy { boolean($0) == false }
            }
            throw deliveryError("Unsupported Vercel deploymentEnabled.")
        }
        return legacy == false
    }
}

struct ProductionDeliveryInspection: Sendable {
    let repository: GitHubCI.Repository?
    fileprivate let published: PublishedDelivery?
    let projects: [WebsiteProject]
    let hasDeliveryConfiguration: Bool
    let inventoryProblem: String?

    static func load(_ context: RepositoryInspectionContext) async throws -> Self {
        let repository = GitHubCI.repository(context.snapshot.remoteURL)
        let published = repository.flatMap { try? PublishedDelivery.load($0, root: context.snapshot.url) }
        let rootID = try WebsiteDomains.projectID(context)
        let paths = try context.trackedPaths(matching: [":(glob)**/vercel.json", ":(glob)**/vercel.ts"])
        let linkFiles = Set([".vercel/project.json"] + paths.map { path in
            let parent = (path as NSString).deletingLastPathComponent
            return parent.isEmpty ? ".vercel/project.json" : parent + "/.vercel/project.json"
        })
        var explicit = Set([rootID, published?.expectedProjectID].compactMap { $0 })
        var bindingTeams: [String: Set<String>] = [:]
        func addBinding(_ id: String?, _ team: String?) throws {
            guard let id, WebsiteDomainInventory.identifier(id),
                  team.map(WebsiteDomainInventory.identifier) ?? true else {
                throw deliveryError("Invalid local Vercel project identity.")
            }
            explicit.insert(id)
            if let team { bindingTeams[id, default: []].insert(team) }
        }
        for path in linkFiles.sorted() where try context.exists(path) {
            let link = try context.jsonObject(path)
            try addBinding(link["projectId"] as? String, link["orgId"] as? String)
        }
        if try context.exists(".vercel/repo.json") {
            let link = try context.jsonObject(".vercel/repo.json")
            guard let projects = link["projects"] as? [[String: Any]], projects.count <= 32 else {
                throw deliveryError("Invalid local Vercel monorepo identity.")
            }
            for project in projects { try addBinding(project["id"] as? String, project["orgId"] as? String) }
        }
        let hasConfiguration = !paths.isEmpty || !explicit.isEmpty || (try? context.exists(deliveryWorkflow)) == true
        func result(_ projects: [WebsiteProject] = [], reason: String? = nil) -> Self {
            Self(repository: repository, published: published, projects: projects,
                 hasDeliveryConfiguration: hasConfiguration, inventoryProblem: reason)
        }
        if published?.appAllowlist?.destination == "cloudflare-worker", explicit.isEmpty, paths.isEmpty { return result() }
        guard repository != nil || hasConfiguration else { return result() }
        let repositoryName = repository.map { ($0.owner + "/" + $0.name).lowercased() }
        let projects: [WebsiteProject]
        do {
            projects = try await RepositoryProductionDeliveryChecks.inventory.load(loader: {
                guard ProcessInfo.processInfo.environment["REPOMAN_VERCEL_EXECUTABLE"] != nil else {
                    throw deliveryError("A sanitized Vercel executor must be selected.")
                }
                return try WebsiteDomainInventory.load(production: true)
            }).projects
        } catch { return result(reason: "The selected Vercel metadata reader is missing, denied or unavailable.") }

        let matched = projects.filter { project in
            if let teams = bindingTeams[project.id],
               teams.count != 1 || project.delivery?.teamID != teams.first { return false }
            if let name = project.repository { return name == repositoryName }
            return explicit.contains(project.id)
        }
        let unmatched = explicit.subtracting(matched.map(\.id))
        if !unmatched.isEmpty || (matched.isEmpty && hasConfiguration) {
            return result(matched, reason: "A declared Vercel project could not be verified against accessible project and Git identities.")
        }
        if let expected = published?.appAllowlist, expected.destination == "vercel",
           let project = matched.first(where: { $0.id == expected.projectID }), project.delivery?.teamID != expected.teamID {
            return result(matched.filter { $0.id != project.id }, reason: "Vercel and the published allowlist identify different teams for the declared project.")
        }
        return result(matched)
    }
}

private enum ProductionActionsEvidence {
    static func verify(_ target: VercelProductionProject.Target, head: ProductionGitHubHead, root: URL) async -> Bool {
        guard let runID = target.prebuiltRun, CheckSupport.matches(runID, #"\A[1-9][0-9]{0,17}\z"#),
              let sha = target.prebuiltCommit, fullCommit(sha), let created = target.createdAt, created > 0 else { return false }
        let recordedAttempt = target.prebuiltRunAttempt.flatMap { CheckSupport.matches($0, #"\A[1-9][0-9]{0,2}\z"#) ? Int($0) : nil }
        guard target.prebuiltRunAttempt == nil || recordedAttempt != nil else { return false }
        let request = "/repos/" + head.identity + "/actions/runs/" + runID
        do {
            guard let run = try read(request), (run["id"] as? Int64).map(String.init) == runID,
                  run["status"] as? String == "completed",
                  recordedAttempt != nil || run["conclusion"] as? String == "success",
                  run["head_branch"] as? String == head.branch, run["head_sha"] as? String == sha,
                  let path = run["path"] as? String, CheckSupport.matches(path, workflowPathPattern),
                  (run["head_repository"] as? [String: Any])?["id"] as? Int64 == head.databaseID,
                  (run["repository"] as? [String: Any])?["id"] as? Int64 == head.databaseID,
                  let latestAttempt = run["run_attempt"] as? Int, (1...999).contains(latestAttempt),
                  (recordedAttempt ?? latestAttempt) <= latestAttempt else { return false }
            let attempt = recordedAttempt ?? latestAttempt
            guard let jobs = try read(request + "/attempts/\(attempt)/jobs"), let total = jobs["total_count"] as? Int,
                  let rows = jobs["jobs"] as? [[String: Any]], total == rows.count else { return false }
            let recipe = try buildRecipes(root: root, identity: head.identity, sha: sha, path: path,
                                          references: run["referenced_workflows"] as? [[String: Any]] ?? [])
            let date = ISO8601DateFormatter()
            let deploymentTime = Date(timeIntervalSince1970: Double(created) / 1000)
            let matches = rows.filter { row in
                // A later failure (such as promotion) can leave a valid upload for a successful retry.
                let completed = row["conclusion"] as? String == "success" ||
                    (recordedAttempt != nil && row["status"] as? String == "completed" &&
                     row["conclusion"] as? String == "failure")
                guard completed, row["run_id"] as? Int64 == Int64(runID),
                      row["head_sha"] as? String == sha,
                      let steps = row["steps"] as? [[String: Any]] else { return false }
                return recipe.contains { pair in
                    guard pair.jobName == nil || row["name"] as? String == pair.jobName else { return false }
                    let builds = steps.filter { $0["name"] as? String == pair.build && $0["conclusion"] as? String == "success" }
                    let uploads = steps.filter { $0["name"] as? String == pair.upload && $0["conclusion"] as? String == "success" }
                    guard builds.count == 1, uploads.count == 1,
                          let built = builds.first?["completed_at"] as? String, let builtAt = date.date(from: built),
                          let start = uploads.first?["started_at"] as? String, let startAt = date.date(from: start),
                          let end = uploads.first?["completed_at"] as? String, let endAt = date.date(from: end) else { return false }
                    return builtAt <= startAt && startAt <= deploymentTime && deploymentTime <= endAt.addingTimeInterval(1)
                }
            }
            return matches.count == 1
        } catch { return false }
    }

    private static func read(_ path: String) throws -> [String: Any]? {
        let bytes = try GitHubCLI.run(["api", "--hostname", "github.com", "--method", "GET", path])
        return try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
    }

    private struct Recipe {
        let jobName: String?
        let build: String
        let upload: String
    }

    private static func buildRecipes(root: URL, identity: String, sha: String, path: String, references: [[String: Any]]) throws -> [Recipe] {
        let tree = DeliveryTree(root: root, sha: sha)
        guard let caller = try tree.read(path) else { return [] }
        let sharedPath = ".github/workflows/vercel-prebuilt.yml"
        let prefix = "tsilva/.github/" + sharedPath + "@"
        func recorded(_ reference: String, at revision: String) -> Bool {
            references.contains { $0["path"] as? String == reference && $0["sha"] as? String == revision }
        }
        var result = try recipes(in: caller)
        for job in try DeliveryWorkflow.jobs(caller) {
            guard let ref = job.uses else { continue }
            if ref.hasPrefix(prefix) {
                let revision = String(ref.dropFirst(prefix.count))
                if fullCommit(revision), recorded(ref, at: revision),
                   let workflow = try DeliveryTree.shared(revision, beside: root).read(sharedPath) {
                    result += try recipes(in: workflow)
                }
            } else if ref.hasPrefix("./"), let callerName = job.displayName {
                let localPath = String(ref.dropFirst(2))
                guard CheckSupport.matches(localPath, workflowPathPattern),
                      recorded(identity + "/" + localPath + "@" + sha, at: sha),
                      let workflow = try tree.read(localPath),
                      let lines = try? WorkflowInspection.lines(workflow),
                      WorkflowInspection.events(lines).contains("workflow_call"),
                      let localRecipes = try? recipes(in: workflow, calledBy: callerName) else { continue }
                result += localRecipes
            }
        }
        return result
    }

    private static func recipes(in source: String, calledBy callerName: String? = nil) throws -> [Recipe] {
        let jobNames: [String: String] = if callerName == nil { [:] } else {
            try Dictionary(uniqueKeysWithValues: DeliveryWorkflow.jobs(source).compactMap { job in
                job.displayName.map { (job.name, $0) }
            })
        }
        let steps = try WorkflowInspection.steps(source, includeInputs: true, inputKeys: ["ref", "repository", "sparse-checkout"])
        return steps.enumerated().compactMap { index, build -> Recipe? in
            guard !build.toleratesFailure,
                  steps.prefix(index).contains(where: {
                      $0.job == build.job && $0.uses?.hasPrefix("actions/checkout@") == true
                          && WorkflowInspection.isSameRepositoryCheckout($0, repository: nil)
                          && WorkflowInspection.isCurrentWorkflowRef($0.inputs["ref"])
                  }),
                  build.commands.contains(where: { CheckSupport.matches($0, #"\bvercel\s+build\b.*--prod\b"#) }) else { return nil }
            let uploads = steps.dropFirst(index + 1).filter { step in
                guard !step.toleratesFailure, step.job == build.job else { return false }
                let command = step.commands.joined(separator: "\n")
                return CheckSupport.matches(command, #"\bvercel\s+deploy\b"#)
                    && command.contains("--prebuilt") && command.contains("--prod")
                    && command.contains("prebuiltCommit=") && command.contains("prebuiltRun=")
            }
            guard uploads.count == 1, let upload = uploads.first else { return nil }
            let jobName = callerName.flatMap { parent in jobNames[build.job].map { parent + " / " + $0 } }
            guard callerName == nil || jobName != nil else { return nil }
            return Recipe(jobName: jobName, build: build.label, upload: upload.label)
        }
    }
}

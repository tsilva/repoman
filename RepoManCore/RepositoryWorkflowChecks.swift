import Foundation

enum RepositoryWorkflowChecks {
    static func checks() -> [RepositoryCheck] {
        [
            CheckSupport.check("ci.mutableActions", "Actions references are mutable", .ci, "lock.shield", inspect: { context, _ in
                var findings: [RepositoryFinding] = []
                let lockfile = (try? context.readText(".github/workflows/actions.lock")).map(WorkflowActionLock.init)
                for (path, _) in try CheckSupport.applicableWorkflows(context) {
                    let references = try context.workflowReferences(path)
                    let steps = Set(try context.workflowSteps(path).compactMap(\.uses))
                    let mutable = references.filter { reference in
                        if reference.hasPrefix("./") || reference.hasPrefix("$/") { return false }
                        if reference.hasPrefix("docker://") { return !CheckSupport.matches(reference, #"@sha256:[0-9a-fA-F]{64}$"#) }
                        if steps.contains(reference) {
                            if lockfile?.pins(reference, in: path) == true { return false }
                        } else if SharedWorkflowPolicy.protectedMainReferences.contains(reference) {
                            return false
                        }
                        return !CheckSupport.matches(reference, #"@[0-9a-fA-F]{40}$"#)
                    }
                    if !mutable.isEmpty { findings.append(CheckSupport.finding(context, "ci.mutableActions", path, "Actions references are mutable",
                        "External actions or reusable workflows lack immutable commit hashes: " + Set(mutable).sorted().joined(separator: ", "), .ci, "lock.shield")) }
                }
                return findings
            }),
            CheckSupport.fileCheck("ci.suppressedFailures", "Validation failures are suppressed", .ci, "exclamationmark.shield",
                paths: { try CheckSupport.applicableWorkflows($0).map { $0.0 } }, evaluate: { context, _, path in
                    var evidence: [String] = []
                    var needsControlFlowReview = false
                    for step in try context.workflowSteps(path) {
                        let command = step.commands.joined(separator: "\n")
                        guard WorkflowCoverage.validationCommand(command) else { continue }
                        if step.toleratesFailure || CheckSupport.matches(command, #"(?:\|\|\s*(?:true\b|exit\s+0\b)|(?:^|[;\n])\s*exit\s+0\b)"#) {
                            evidence.append("\(step.label) runs validation while allowing a failure. Review whether this is an intentional optional diagnostic.")
                        } else if CheckSupport.matches(command, #"set\s+\+e\b"#) {
                            // A wrapper may capture and propagate the validation status after diagnostics.
                            needsControlFlowReview = true
                        }
                    }
                    let findings = evidence.isEmpty ? [] : [CheckSupport.finding(context, "ci.suppressedFailures", path,
                        "Validation failures are suppressed", evidence.joined(separator: "\n"), .ci, "exclamationmark.shield")]
                    if needsControlFlowReview {
                        return .partial(findings, "\(path): Validation uses set +e; review whether its exit status is propagated. Shell control flow is outside this check's scope.")
                    }
                    return .findings(findings)
                })
        ]
    }
}

enum SharedWorkflowPolicy {
    static let nodeCI = "tsilva/.github/.github/workflows/node-pnpm-ci.yml@main"

    // These are the entry points documented in the hub's caller guide. Full
    // SHA requirements still apply to step actions and other reusable workflows.
    static let protectedMainReferences = Set([nodeCI] + [
        "secret-scanning", "dependency-review", "lighthouse-ci",
        "production-runtime-sync", "production-ga4-runtime-sync", "production-vercel-prebuilt",
        "production-sentry-prebuilt", "production-sentry-trusted-prebuilt", "production-sentry-static-prebuilt"
    ].map { "tsilva/.github/.github/workflows/\($0).yml@main" })
}

/// Reads the generated lockfile structure used by GitHub. A malformed or
/// unsupported entry leaves the corresponding reference subject to pin checks.
private struct WorkflowActionLock {
    private let workflows: [String: Set<String>]
    private let pinned: Set<String>

    init(_ source: String) {
        let lines = source.components(separatedBy: .newlines).compactMap { raw -> WorkflowInspection.Line? in
            let text = InspectionConfig.withoutComment(raw)
            guard !text.isEmpty else { return nil }
            return WorkflowInspection.Line(indent: raw.prefix { $0 == " " }.count, text: text)
        }
        guard lines.contains(where: { $0.indent == 0 && $0.field == "version" && InspectionConfig.scalar($0.value) == "v0.0.3" }) else {
            workflows = [:]
            pinned = []
            return
        }
        workflows = Self.section("workflows", in: lines).mapValues { body in
            Set(body.compactMap { line in
                guard line.text.hasPrefix("- ") else { return nil }
                return InspectionConfig.scalar(String(line.text.dropFirst(2)))
            })
        }
        pinned = Set(Self.section("dependencies", in: lines).compactMap { reference, body in
            var fields: [String: String] = [:]
            for line in body {
                guard fields[line.field] == nil, let value = InspectionConfig.scalar(line.value) else { return nil }
                fields[line.field] = value
            }
            guard let ref = reference.split(separator: "@").last, fields["ref"] == String(ref),
                  let commit = fields["commit"], CheckSupport.matches(commit, #"^sha1-[0-9a-fA-F]{40}$"#),
                  let owner = fields["owner_id"].flatMap(UInt64.init), owner > 0,
                  let repository = fields["repo_id"].flatMap(UInt64.init), repository > 0 else { return nil }
            return reference
        })
    }

    func pins(_ reference: String, in workflow: String) -> Bool {
        pinned.contains(reference) && workflows[workflow]?.contains(reference) == true
    }

    private static func section(_ name: String, in lines: [WorkflowInspection.Line]) -> [String: [WorkflowInspection.Line]] {
        let headings = lines.indices.filter { lines[$0].indent == 0 && lines[$0].text == name + ":" }
        guard headings.count == 1, let index = headings.first else { return [:] }
        let body = Array(lines.dropFirst(index + 1).prefix { $0.indent > 0 })
        guard let indent = body.first?.indent else { return [:] }
        let entries = body.indices.filter { body[$0].indent == indent }
        var result: [String: [WorkflowInspection.Line]] = [:]
        for (offset, start) in entries.enumerated() {
            let heading = body[start].text
            guard heading.hasSuffix(":"), let key = InspectionConfig.scalar(String(heading.dropLast())), result[key] == nil else { return [:] }
            let end = offset + 1 == entries.count ? body.count : entries[offset + 1]
            result[key] = Array(body[(start + 1)..<end])
        }
        return result
    }
}

/// A structural reader for block-form Actions jobs and steps; it never executes YAML or scripts.
/// Unsupported flow jobs, anchors, or conditional failure/working-directory settings stay unknown.
enum WorkflowInspection {
    struct Line {
        let indent: Int
        let text: String
        var field: String {
            String(text.split(separator: ":", maxSplits: 1).first ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "- \"'"))
        }
        var value: String {
            guard let colon = text.firstIndex(of: ":") else { return "" }
            return String(text[text.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        }
    }
    struct Step {
        let job: String
        let label: String
        let commands: [String]
        let workingDirectory: String?
        let toleratesFailure: Bool
        let uses: String?
        let inputs: [String: String]
        let jobConditional: Bool
        let stepConditional: Bool
        var conditional: Bool { jobConditional || stepConditional }
        var shell: String? = nil
    }
    static func isCurrentRepositoryCheckout(_ step: Step, repository: String?) -> Bool {
        isSameRepositoryCheckout(step, repository: repository) &&
            isCurrentWorkflowRef(step.inputs["ref"]) && !step.conditional
    }
    static func isSameRepositoryCheckout(_ step: Step, repository: String?) -> Bool {
        let declared = step.inputs["repository"]
        let same = declared == nil || declared == "${{ github.repository }}" ||
            (repository != nil && declared?.lowercased() == repository?.lowercased())
        return same && step.inputs["sparse-checkout"] == nil
    }
    static func isCurrentWorkflowRef(_ ref: String?) -> Bool {
        ref == nil || ref == "" || ref == "${{ github.sha }}"
    }
    static func lines(_ source: String) throws -> [Line] {
        var lines: [Line] = [], scalarIndent: Int?
        for raw in source.components(separatedBy: .newlines) {
            let text = InspectionConfig.withoutComment(raw)
            guard !text.isEmpty else { continue }
            let indent = raw.prefix { $0 == " " }.count
            if let scalar = scalarIndent, indent <= scalar { scalarIndent = nil }
            if scalarIndent == nil {
                guard !raw.prefix(while: { $0.isWhitespace }).contains("\t"),
                      !CheckSupport.matches(text, #"^(?:<<:|[^:]+:\s*[&*])"#) else {
                    throw InspectionError.blocked("Workflow YAML anchors or tabs require manual review.")
                }
            }
            let line = Line(indent: indent, text: text)
            lines.append(line)
            if scalarIndent == nil, line.value.hasPrefix("|") || line.value.hasPrefix(">") { scalarIndent = indent }
        }
        guard let jobs = lines.first(where: { $0.indent == 0 && $0.field == "jobs" }), jobs.value.isEmpty || jobs.value == "{}" else {
            throw InspectionError.blocked("Workflow jobs need supported block YAML.")
        }
        return lines
    }
    static func block(_ lines: [Line], _ index: Int) -> [Line] {
        Array(lines.dropFirst(index + 1).prefix { $0.indent > lines[index].indent })
    }

    struct LighthouseEvidence {
        var hosts: Set<String> = []
        var localBuild = false
        var unresolvedTarget = false
    }

    static func events(_ lines: [Line]) -> Set<String> {
        let triggers = lines.indices.filter { lines[$0].indent == 0 && lines[$0].field == "on" }
        guard triggers.count == 1, let trigger = triggers.first else { return [] }
        let triggerValue = lines[trigger].value
        guard !triggerValue.hasPrefix("{") else { return [] }
        let triggerBlock = block(lines, trigger)
        let events = triggerValue.isEmpty
            ? fieldIndices(triggerBlock).map { triggerBlock[$0].field }
            : triggerValue.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).components(separatedBy: ",").compactMap {
                InspectionConfig.scalar($0.trimmingCharacters(in: .whitespaces))
            }
        return Set(events)
    }
    static func lighthouseEvidence(_ lines: [Line], readScript: (String) throws -> String? = { _ in nil }) throws -> LighthouseEvidence {
        let unsupported = InspectionError.blocked("Unsupported Lighthouse workflow syntax.")
        var evidence = LighthouseEvidence()
        guard let jobsIndex = lines.firstIndex(where: { $0.indent == 0 && $0.field == "jobs" }) else { throw unsupported }
        let events = events(lines)
        guard !events.isEmpty else { throw unsupported }
        // A reusable definition alone is not a workflow entrypoint.
        guard events.contains(where: { $0 != "workflow_call" }) else { return evidence }

        func disabled(_ fields: [Line]) -> Bool {
            guard let raw = InspectionConfig.scalar(fields.first(where: { $0.field == "if" })?.value) else { return false }
            return raw == "false" || CheckSupport.matches(raw, #"^\$\{\{\s*false\s*\}\}$"#)
        }
        func recordURL(_ url: String) {
            guard !url.contains("$"), let parsed = URLComponents(string: url),
                  parsed.scheme == "https", parsed.user == nil, parsed.password == nil,
                  parsed.port == nil || parsed.port == 443, let host = parsed.host else {
                evidence.unresolvedTarget = true
                return
            }
            evidence.hosts.insert(host.lowercased())
        }
        func recordTargets(_ body: [Line], input: String, localBuild: Bool) throws {
            guard let with = fieldIndices(body).first(where: { body[$0].field == "with" }) else {
                evidence.localBuild = evidence.localBuild || localBuild
                return
            }
            guard body[with].value.isEmpty || body[with].value == "{}" else { throw unsupported }
            let inputs = block(body, with)
            guard let index = fieldIndices(inputs).first(where: { inputs[$0].field == input }) else {
                evidence.localBuild = evidence.localBuild || localBuild
                return
            }
            let raw = inputs[index].value
            let urls = raw.hasPrefix("|") ? block(inputs, index).map(\.text) : [InspectionConfig.scalar(raw) ?? raw]
            for url in urls where !url.isEmpty { recordURL(url) }
        }
        func uses(_ fields: [Line], _ action: String) -> Bool {
            guard let reference = InspectionConfig.scalar(fields.first(where: { $0.field == "uses" })?.value),
                  let at = reference.firstIndex(of: "@"), at < reference.index(before: reference.endIndex) else { return false }
            return reference[..<at].lowercased() == action
        }
        let jobs = block(lines, jobsIndex)
        for index in fieldIndices(jobs) {
            guard jobs[index].value.isEmpty else { throw unsupported }
            let job = block(jobs, index)
            let fields = fieldIndices(job).map { job[$0] }
            guard !disabled(fields) else { continue }
            if uses(fields, "tsilva/.github/.github/workflows/lighthouse-ci.yml") {
                try recordTargets(job, input: "url", localBuild: false)
            }
            guard let steps = fieldIndices(job).first(where: { job[$0].field == "steps" }) else { continue }
            guard job[steps].value.isEmpty || job[steps].value == "[]",
                  !fields.contains(where: { $0.text.hasPrefix("- ") }) else { throw unsupported }
            let stepLines = block(job, steps)
            for start in fieldIndices(stepLines) {
                let line = stepLines[start]
                guard line.text.hasPrefix("- "), !line.text.hasPrefix("- {") else { throw unsupported }
                let body = [Line(indent: line.indent + 2, text: String(line.text.dropFirst(2)))] + block(stepLines, start)
                let properties = fieldIndices(body).map { body[$0] }
                guard !disabled(properties) else { continue }
                if uses(properties, "treosh/lighthouse-ci-action") {
                    try recordTargets(body, input: "urls", localBuild: true)
                }
                if let run = fieldIndices(body).first(where: { body[$0].field == "run" }) {
                    let raw = body[run].value
                    let commands = raw.hasPrefix("|") || raw.hasPrefix(">") ? block(body, run).map(\.text) : [InspectionConfig.scalar(raw) ?? raw]
                    let autorun = #"^(?:lhci|npx\s+(?:lhci|@lhci/cli)|(?:npm\s+exec\s+--|pnpm\s+exec)\s+lhci)\s+autorun$"#
                    if let first = commands.first, !raw.hasPrefix(">"), CheckSupport.matches(first, autorun) {
                        evidence.localBuild = true
                    } else if commands.contains(where: { CheckSupport.matches($0, autorun) }) {
                        evidence.unresolvedTarget = true
                    }
                    guard let call = CheckSupport.captures(InspectionConfig.scalar(raw) ?? raw,
                        #"^node\s+(?:\./)?([A-Za-z0-9_][A-Za-z0-9_./-]*\.m?js)$"#).first,
                        !call[1].split(separator: "/").contains(".."),
                        let env = fieldIndices(body).first(where: { body[$0].field == "env" }),
                        body[env].value.isEmpty else { continue }
                    let environment = block(body, env)
                    let targets = fieldIndices(environment).filter { environment[$0].field == "LIGHTHOUSE_URL" }
                    guard !targets.isEmpty else { continue }
                    guard let source = try readScript(call[1]), lighthouseUsesEnvironmentURL(source) else { continue }
                    guard targets.count == 1,
                          WorkflowCoverage.normalizedDirectory(try workingDirectory(properties) ?? ".") == ".",
                          !fields.contains(where: { $0.field == "defaults" }),
                          !lines.contains(where: { $0.indent == 0 && $0.field == "defaults" }) else {
                        evidence.unresolvedTarget = true
                        continue
                    }
                    recordURL(InspectionConfig.scalar(environment[targets[0]].value) ?? "")
                }
            }
        }
        return evidence
    }

    private static func lighthouseUsesEnvironmentURL(_ source: String) -> Bool {
        // Retain quoted import specifiers; ignore comments and template literal text.
        let patterns = #"/\*[\s\S]*?\*/|//[^\r\n]*|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\x60(?:\\[\s\S]|[^\x60\\])*\x60"#
        guard let literals = try? NSRegularExpression(pattern: patterns) else { return false }
        let code = NSMutableString(string: source)
        let matches = literals.matches(in: source, range: NSRange(source.startIndex..., in: source))
        for match in matches.reversed() {
            let text = (source as NSString).substring(with: match.range)
            if text.hasPrefix("/") || text.hasPrefix("`") {
                code.replaceCharacters(in: match.range, with: text.contains("\n") ? "\n" : " ")
            }
        }
        let statements = code as String
        let importLighthouse = #"(?m)^[ \t]*(?:import\s+lighthouse\s+from\s+['"]lighthouse['"]|const\s+lighthouse\s*=\s*\(await\s+import\(['"]lighthouse['"]\)\)\.default)\s*;?[ \t]*$"#
        guard CheckSupport.matches(statements, importLighthouse) else { return false }
        let argument = #"process\.env\.LIGHTHOUSE_URL"#
        let binding = #"(?m)^[ \t]*const\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?:auditUrl\(\s*)?"# + argument + #"\b"#
        let targets = [argument] + CheckSupport.captures(statements, binding).map { $0[1] }
        let invocation = #"(?m)^[ \t]*(?:const\s+[A-Za-z_][A-Za-z0-9_]*\s*=\s*)?await\s+lighthouse\(\s*(?:"#
        return CheckSupport.matches(statements, invocation + targets.joined(separator: "|") + #")\s*[,)]"#)
    }

    private static func fieldIndices(_ lines: [Line]) -> [Int] {
        guard let indent = lines.first?.indent else { return [] }
        return lines.indices.filter { lines[$0].indent == indent }
    }

    private static func failurePolicy(_ lines: [Line], indent: Int) throws -> Bool {
        guard let raw = lines.first(where: { $0.indent == indent && $0.field == "continue-on-error" })?.value else { return false }
        guard ["true", "false"].contains(raw) else { throw InspectionError.blocked("Conditional continue-on-error needs manual review.") }
        return raw == "true"
    }
    private static func workingDirectory(_ lines: [Line]) throws -> String? {
        guard let raw = lines.first(where: { $0.field == "working-directory" })?.value else { return nil }
        guard !raw.contains("${{"), !raw.hasPrefix("{") else { throw InspectionError.blocked("Dynamic workflow working-directory needs manual review.") }
        return InspectionConfig.scalar(raw)
    }
    static func references(_ source: String) throws -> [String] {
        return try references(lines(source))
    }
    struct ReferenceInspection { let references: [String]; let reasons: [String] }
    static func references(_ lines: [Line]) throws -> [String] {
        let inspection = referenceInspection(lines)
        guard inspection.reasons.isEmpty else { throw InspectionError.blocked(inspection.reasons.joined(separator: " ")) }
        return inspection.references
    }
    /// Retain proven literal references when another step uses unsupported syntax.
    static func referenceInspection(_ lines: [Line]) -> ReferenceInspection {
        var references: [String] = [], reasons: [String] = [], scalarIndent: Int?
        for line in lines {
            if let indent = scalarIndent {
                if line.indent > indent { continue }
                scalarIndent = nil
            }
            if line.value.hasPrefix("|") || line.value.hasPrefix(">") { scalarIndent = line.indent; continue }
            if line.field == "uses" {
                if let reference = InspectionConfig.scalar(line.value), !reference.isEmpty, !reference.contains("${{") {
                    references.append(reference)
                } else { reasons.append("Dynamic or empty action reference needs manual review.") }
            }
            if line.text.hasPrefix("- {") || (line.field == "steps" && !line.value.isEmpty && line.value != "[]") {
                reasons.append("Inline workflow steps require manual review.")
            }
        }
        return ReferenceInspection(references: references, reasons: reasons)
    }
    static func steps(_ source: String, includeInputs: Bool = false, inputKeys: Set<String>? = nil) throws -> [Step] {
        return try steps(lines(source), includeInputs: includeInputs, inputKeys: inputKeys)
    }
    static func steps(_ all: [Line], includeInputs: Bool = false, inputKeys: Set<String>? = nil, checkoutInputKeys: Set<String> = []) throws -> [Step] {
        guard let jobsIndex = all.firstIndex(where: { $0.indent == 0 && $0.field == "jobs" }) else { return [] }
        let jobs = block(all, jobsIndex)
        guard let jobIndent = jobs.first?.indent else { return [] }
        let global = Array(all.prefix(jobsIndex))
        let globalDirectory = try workingDirectory(global.filter { $0.field == "working-directory" })
        var result: [Step] = []
        for index in jobs.indices where jobs[index].indent == jobIndent {
            guard jobs[index].value.isEmpty else { throw InspectionError.blocked("Inline jobs require manual review.") }
            let job = block(jobs, index)
            let fieldIndent = job.first?.indent ?? jobIndent + 2
            let jobConditional = job.contains { $0.indent == fieldIndent && $0.field == "if" }
            let tolerates = try failurePolicy(job, indent: fieldIndent)
            guard let stepsIndex = job.firstIndex(where: { $0.indent == fieldIndent && $0.field == "steps" }) else { continue }
            guard job[stepsIndex].value.isEmpty || job[stepsIndex].value == "[]" else { throw InspectionError.blocked("Inline workflow steps require manual review.") }
            let defaults = Array(job.prefix(stepsIndex))
            let jobDirectory = try workingDirectory(defaults) ?? globalDirectory
            let lines = block(job, stepsIndex)
            guard let stepIndent = lines.first?.indent else { continue }
            var number = 0
            for start in lines.indices where lines[start].indent == stepIndent {
                guard lines[start].text.hasPrefix("- "), !lines[start].text.hasPrefix("- {") else { throw InspectionError.blocked("Unsupported workflow step syntax.") }
                number += 1
                let content = [Line(indent: stepIndent + 2, text: String(lines[start].text.dropFirst(2)))] + block(lines, start)
                let properties = content.filter { $0.indent == stepIndent + 2 }
                let label = InspectionConfig.scalar(properties.first { $0.field == "name" }?.value) ?? "\(jobs[index].field) step \(number)"
                let failure = try failurePolicy(properties, indent: stepIndent + 2) || tolerates
                var commands: [String] = []
                for runIndex in content.indices where content[runIndex].indent == stepIndent + 2 && content[runIndex].field == "run" {
                    let value = content[runIndex].value
                    if value.hasPrefix(">") { commands.append(block(content, runIndex).map(\.text).joined(separator: " ")) }
                    else if value.hasPrefix("|") { commands += block(content, runIndex).map(\.text) }
                    else { commands.append(InspectionConfig.scalar(value) ?? value) }
                }
                var inputs: [String: String] = [:]
                let uses = InspectionConfig.scalar(properties.first { $0.field == "uses" }?.value)
                let selectedKeys = uses?.lowercased().hasPrefix("actions/checkout@") == true ? inputKeys.map { $0.union(checkoutInputKeys) } : inputKeys
                if includeInputs, let withIndex = content.firstIndex(where: { $0.indent == stepIndent + 2 && $0.field == "with" }) {
                    let value = content[withIndex].value
                    let relevant = selectedKeys == nil || selectedKeys!.contains(where: { value.contains($0) })
                    guard value.isEmpty || !relevant else { throw InspectionError.blocked("Inline workflow action inputs need manual review.") }
                    let inputLines = block(content, withIndex)
                    let fields = fieldIndices(inputLines).map { inputLines[$0] }.filter { selectedKeys?.contains($0.field) ?? true }
                    guard fields.allSatisfy({ !$0.value.hasPrefix("|") && !$0.value.hasPrefix(">") }) else {
                        throw InspectionError.blocked("Unsupported workflow action input syntax.")
                    }
                    for field in fields {
                        guard inputs[field.field] == nil else { throw InspectionError.blocked("Duplicate workflow action input.") }
                        inputs[field.field] = InspectionConfig.scalar(field.value)
                    }
                }
                result.append(Step(job: jobs[index].field, label: label, commands: commands, workingDirectory: try workingDirectory(properties) ?? jobDirectory,
                                   toleratesFailure: failure, uses: uses, inputs: inputs,
                                   jobConditional: jobConditional, stepConditional: properties.contains { $0.field == "if" },
                                   shell: InspectionConfig.scalar(properties.first { $0.field == "shell" }?.value ?? defaults.first { $0.field == "shell" }?.value ?? global.first { $0.field == "shell" }?.value)))
            }
        }
        return result
    }
}

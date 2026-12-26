import Foundation
import CryptoKit

extension FleetReview {
    struct Batch: Decodable {
        let draft, audience, review: String
        let repositories: [Entry]
        struct Entry: Decodable {
            let repo, base, digest, branch: String
            let id: Int
            let files: [String]
            let existingPRs: [Int]
        }
    }
    struct Comparison: Decodable {
        let component, status: String
        let review, changed, contracts: [String]
        let proposals: [Change]
        struct Change: Decodable {
            let repo, head, base, file: String
            let number: Int
            let callerChanged, currentReference: Bool
        }
    }
    struct PullKey: Codable, Hashable {
        let repo, branch, revision, head, base, files: String
        let id, number: Int
        let isPrivate: Bool
    }
    struct Reconciliation: Decodable {
        let snapshot, observed: String
        let results: [Result]
        struct Result: Decodable {
            let key: PullKey
            let status: String
            let baseTree, headTree, checks: String?
        }
    }
    struct Decision: Encodable {
        let action, audience, effect: String
        var members: [Member]
        struct Member: Encodable {
            let label, revision: String
            var head: String?
            var files: [String] = []
            var digest: String?
        }
    }

    func key(_ row: Row, _ pr: Row.PR) -> PullKey? {
        guard let revision = row.head, let branch = row.branch, let visibility = row.private,
              let head = pr.head, let base = pr.base, let files = pr.files, pr.truncated == false,
              pr.number > 0, Self.sha(head), Self.sha(base), Self.sha(revision), !branch.isEmpty,
              files.wholeMatch(of: #/[a-f0-9]{64}/#) != nil else { return nil }
        return PullKey(repo: row.repo, branch: branch, revision: revision, head: head, base: base,
                       files: files, id: row.id, number: pr.number, isPrivate: visibility)
    }
    func pulls(_ rows: [Row]) -> [PullKey] {
        guard options.mode == .health || options.mode == .all else { return [] }
        return rows.flatMap { row in (row.dependabot ?? []).compactMap { key(row, $0) } }
    }

    mutating func reconcile(_ rows: [Row], snapshot: Snapshot) throws {
        let requested = Set(pulls(rows))
        var verified = [PullKey: Reconciliation.Result]()
        if let live = evidence.reconciliation {
            if live.snapshot == snapshot.snapshot && fresh(live.observed, hours: 1) {
                for result in live.results {
                    guard requested.contains(result.key), verified[result.key] == nil else { throw Self.malformed }
                    verified[result.key] = result
                }
            } else {
                report.add(.health, "fleet", "reconciliation", .incomplete, "Refresh changed or stale PR evidence")
            }
        }
        // The protected periodic snapshot binds these signals to the repository and
        // default branch head. Never fall back to them after a failed live comparison.
        if evidence.reconciliation == nil {
            for k in requested {
                guard let signals = snapshot.signals[k.repo]?.pulls else { continue }
                let matches = signals.filter { $0.number == k.number && $0.head == k.head && $0.base == k.base }
                if matches.count == 1, let signal = matches.first, Self.sha(signal.headTree), Self.sha(signal.baseTree) {
                    verified[k] = .init(key: k, status: "current", baseTree: signal.baseTree,
                                        headTree: signal.headTree, checks: signal.checks)
                } else {
                    verified[k] = .init(key: k, status: "changed", baseTree: nil, headTree: nil, checks: nil)
                }
            }
        }
        var groups = [[String]: [Decision.Member]]()
        for row in rows {
            guard let revision = row.head else { continue }
            let audience = row.private == true ? "private" : "public"
            let delivery = !(row.hosts ?? []).isEmpty || !(row.registered ?? []).isEmpty
            let release = (row.workflows ?? []).contains {
                $0.range(of: "release|publish|deploy|delivery|preview|build|image", options: [.regularExpression, .caseInsensitive]) != nil
            }
            let effect = delivery ? "Production gates" : release ? "Inspect build and release triggers" : "Check push triggers"
            for batch in snapshot.batches {
                for entry in batch.repositories where entry.repo == row.repo {
                    guard entry.id == row.id, entry.base == revision, entry.branch == row.branch,
                          batch.audience == audience, entry.digest == row.proposal,
                          entry.digest.wholeMatch(of: #/[a-f0-9]{64}/#) != nil,
                          !entry.files.isEmpty, entry.files.allSatisfy(Self.safePath),
                          Self.message(batch.draft) == batch.draft, Self.message(batch.review) == batch.review else {
                        report.add(.health, row.repo, "proposal", .incomplete, "Unmatched draft withheld")
                        continue
                    }
                    let review = entry.existingPRs.isEmpty ? batch.review : "Compare overlapping PRs first"
                    groups[[batch.draft, audience, effect + " · " + review], default: []].append(
                        .init(label: row.repo, revision: revision, files: entry.files, digest: entry.digest))
                }
            }
            var seen = Set<Int>()
            for pr in row.dependabot ?? [] {
                guard seen.insert(pr.number).inserted else { throw Self.malformed }
                let label = "\(row.repo)#\(pr.number)"
                var member = Decision.Member(label: label, revision: revision)
                var action = "Refresh missing or partial PR evidence"
                if let k = key(row, pr) {
                    member.head = k.head
                    member.digest = k.files
                    let matches = snapshot.proposed.flatMap { comparison in
                        comparison.proposals.filter {
                            $0.repo == row.repo && $0.head == k.head && $0.base == k.base && $0.number == k.number
                        }.map { (comparison, $0) }
                    }
                    let paths = Set(matches.map { $0.1.file }).sorted()
                    let hash = try SHA256.hash(data: Data(Self.canonical(paths).utf8)).map { String(format: "%02x", $0) }.joined()
                    let covered = !paths.isEmpty && hash == k.files && paths.allSatisfy(Self.safePath)
                    if covered { member.files = paths }
                    let live = verified[k]
                    if let live, live.status != "current" {
                        action = "Refresh changed or unavailable PR"
                    } else if let live, let tree = live.baseTree, Self.sha(tree), tree == live.headTree {
                        action = live.checks == "SUCCESS" && row.ci == "SUCCESS" ? "Review identical Git trees for closure" : "Identical trees need check review"
                    } else if k.base != revision {
                        action = "Revalidate against current base"
                    } else if let live, live.checks != "SUCCESS" {
                        action = "Check failed or missing PR validation"
                    } else if covered {
                        if matches.allSatisfy({ $0.0.status == "same-static-inputs" && $0.0.changed.isEmpty &&
                            $0.0.contracts.isEmpty && !$0.1.callerChanged && $0.1.currentReference }) {
                            action = "Verify runtime inputs for matching workflow pins"
                        } else { action = "Review workflow changes and permissions" }
                    } else { action = "Review dependency diff, provenance and 24-hour age" }
                }
                if action.hasPrefix("Refresh") || (evidence.reconciliation != nil && key(row,pr).map({ verified[$0] == nil }) == true) {
                    report.add(.health, label, "reconciliation", .incomplete, "Current PR evidence unavailable")
                    action = "Refresh changed or unavailable PR"
                }
                groups[[action, audience, effect], default: []].append(member)
            }
        }
        report.decisions = groups.keys.sorted { $0.lexicographicallyPrecedes($1) }.map {
            Decision(action: $0[0], audience: $0[1], effect: $0[2], members: groups[$0]!.sorted { $0.label < $1.label })
        }
    }

    static func safePath(_ path: String) -> Bool {
        !path.hasPrefix("/") && !path.contains("..") && path.wholeMatch(of: #/[A-Za-z0-9._\/-]{1,240}/#) != nil
    }
}

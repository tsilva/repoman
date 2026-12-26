import Foundation

extension FleetReview {
    /// Only the host launcher may resolve these requests to approved service identities.
    struct Plan: Encodable {
        let schema = 1
        let snapshot: String?
        let targets: [Target]
        let pulls: [PullKey]
    }
    struct Target: Codable, Hashable {
        let repo, host, release, service: String
        let id: Int
    }
    struct Live: Decodable {
        let snapshot: String
        let readings: [Reading]
    }
    struct Reading: Decodable {
        let target: Target
        let observed: String
        let count: Int?
        let start, end: String?
        let gap: Gap?
        enum Gap: String, Decodable {
            case inventory, deployment, mapping, reader, contract, partial, response
        }
    }

    func targets(_ rows: [Row]) -> [Target] {
        guard options.mode == .telemetry || options.mode == .all else { return [] }
        var result: [Target] = []
        for row in rows {
            for host in hosts(row) {
                guard let sha = deployment(row, host) else { continue }
                for service in ["ga4", "sentry"] where row.telemetry?[host]?[service] == "required" {
                    result.append(Target(repo: row.repo, host: host, release: sha, service: service, id: row.id))
                }
            }
        }
        return result
    }

    mutating func reviewLive(_ rows: [Row]) throws {
        guard let live = evidence.live else { return }
        guard live.snapshot == report.snapshot else {
            report.add(.telemetry, "fleet", "readers", .incomplete, "Inventory changed during collection")
            return
        }
        let plan = targets(rows)
        var pending = Set(plan)
        let dates = ISO8601DateFormatter()
        for row in live.readings {
            let t = row.target
            guard pending.remove(t) != nil else { throw Self.malformed }
            let key = t.service + "Reader"
            guard fresh(row.observed, hours: 2), let observed = dates.date(from: row.observed) else {
                report.add(.telemetry, t.host, key, .incomplete, "Stale or future provider observation")
                continue
            }
            if let gap = row.gap {
                guard row.count == nil else { throw Self.malformed }
                report.add(.telemetry, t.host, key, .incomplete, "Unavailable · \(gap.rawValue)")
                continue
            }
            guard let count = row.count, count >= 0 else { throw Self.malformed }
            if t.service == "ga4" {
                guard let a = row.start, let b = row.end, let start = dates.date(from: a),
                      let end = dates.date(from: b), end <= observed, observed.timeIntervalSince(end) < 26*3600,
                      (167*3600...169*3600).contains(end.timeIntervalSince(start)) else { throw Self.malformed }
                report.add(.telemetry, t.host, key, .info,
                           "Host aggregate · \(a) to \(b) exclusive · observed \(row.observed)",
                           ["hostPageViews": Double(count)])
            } else {
                report.add(.telemetry, t.host, key, .info,
                           "Production errors for project release \(t.release) · last 7 days · observed \(row.observed)",
                           ["releaseErrors": Double(count)])
            }
        }
        for t in plan where pending.contains(t) {
            report.add(.telemetry, t.host, t.service + "Reader", .incomplete, "Missing provider result")
        }
    }
}

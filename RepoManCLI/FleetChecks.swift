import Foundation

extension FleetReview {
    struct Site: Decodable {
        let host, release, observed: String
        let available, protected, assets, promoted, fresh: Bool?
        let issues: Int?
        let ga4, sentry: Service?
        struct Service: Decodable {
            let configured, transport, receipt: Bool?
            let pageViews: Int?
        }
    }

    func hosts(_ row: Row) -> [String] {
        (row.hosts ?? []).filter { options.hosts.isEmpty || options.hosts.contains($0) }.sorted()
    }

    func deployment(_ row: Row, _ host: String) -> String? {
        guard let d = row.provider, d.hosts?.contains(host) == true, d.ready == true,
              d.verified == true, Self.sha(d.sha), let run = d.run, (Int(run) ?? 0) > 0,
              let attempt = d.verifiedAttempt, attempt > 0, String(attempt) == (d.attempt ?? "1"),
              fresh(d.evidenceTime), fresh(d.domainsChecked) else { return nil }
        return d.sha
    }

    func observation(_ host: String, _ revision: String, hours: Int) -> Site? {
        guard let site = evidence.sites?.first(where: { $0.host == host && $0.release == revision }),
              fresh(site.observed, hours: hours) else { return nil }
        return site
    }

    mutating func reviewHealth(_ rows: [Row]) {
        var alerts: [String: [String]] = [:]
        for row in rows {
            let name = row.repo
            if row.private == true {
                let states = row.privateCI.map { Array($0.values) }
                if states?.contains("active") == true {
                    report.add(.health, name, "privateCI", .finding, "Application CI active")
                } else if let states, states.allSatisfy({ $0.hasPrefix("disabled") }) {
                    report.add(.health, name, "privateCI", .verified, states.isEmpty ? "No application CI detected" : "Disabled")
                } else { report.add(.health, name, "privateCI", .incomplete, "Workflow status unavailable") }
            }
            if let ci = row.ci {
                let status: Status = ["FAILURE","ERROR"].contains(ci) ? .finding : ci == "SUCCESS" ? .verified : .incomplete
                report.add(.health, name, "checks", status, "\(Self.label(ci)) at \(row.head ?? "")")
            } else {
                report.add(.health, name, "checks", .info, "No check rollup reported")
            }
            if let inventory = row.advisories, fresh(inventory.checked) {
                for a in inventory.alerts {
                    let fix = a.fixed.isEmpty ? "no patch reported" : "candidate \(Self.label(a.fixed))"
                    let key = [a.severity, a.id, a.package].map(Self.label).joined(separator: " ") + " · " + fix
                    alerts[key, default: []].append("\(name)#\(a.number)")
                }
            } else { report.add(.health, name, "alerts", .incomplete, "No recent dependency inventory") }
            if let prs = row.dependabot, !prs.isEmpty {
                report.add(.health, name, "dependabot", .info, "Open PRs " + prs.map { "#\($0.number)" }.joined(separator: ", "))
            }
            for issue in row.findings ?? [] where !issue.hasPrefix("Dependabot ") &&
                    !["checks failing on published head","private application CI active"].contains(issue) {
                report.add(.health, name, "drift", .finding, Self.message(issue))
            }
            for gap in (row.gaps ?? []) + (row.onboarding ?? []) where !gap.hasPrefix("Dependabot ") || gap.contains("unavailable") {
                report.add(.health, name, "review", .incomplete, Self.message(gap))
            }
            if row.proposal != nil { report.add(.health, name, "proposal", .info, "Review the matching publication batch") }
            for host in hosts(row) {
                guard let sha = deployment(row, host) else {
                    report.add(.health, host, "delivery", .incomplete, "Unverified project, run, attempt or commit")
                    continue
                }
                report.add(.health, host, "provenance", .verified, "Run \(row.provider?.run ?? "") · \(sha)")
                guard let site = observation(host, sha, hours: 26) else {
                    report.add(.health, host, "production", .incomplete, "Need availability, asset, promotion, freshness and runtime evidence")
                    continue
                }
                for (key, value) in [("availability",site.available), ("assetManifest",site.assets),
                                     ("promotion",site.promoted), ("freshness",site.fresh), ("protection",site.protected)] {
                    report.add(.health, host, key, value == nil ? .incomplete : value == true ? .verified : .finding,
                               value == nil ? "No observation" : "Observed \(site.observed)")
                }
                if row.telemetry?[host]?["sentry"] == "required" || site.issues != nil {
                    if let count = site.issues, count >= 0 {
                        report.add(.health, host, "runtime", count > 0 ? .finding : .verified, "\(count) actionable Sentry issues")
                    } else { report.add(.health, host, "runtime", .incomplete, "No Sentry inventory") }
                }
            }
        }
        let priority = ["critical", "high", "medium", "moderate", "low"]
        func rank(_ key: String) -> Int { priority.firstIndex { key.hasPrefix($0 + " ") } ?? priority.count }
        for key in alerts.keys.sorted(by: { (rank($0), $0) < (rank($1), $1) }) {
            report.add(.health, "fleet", "advisory", .finding, key + " · " + (alerts[key] ?? []).sorted().joined(separator: ", "))
        }
    }

    static func label(_ value: String) -> String {
        value.wholeMatch(of: #/[a-zA-Z0-9._@+\/-]{1,120}/#) == nil ? "unknown" : value
    }

    static func message(_ value: String) -> String {
        guard value.utf8.count <= 240, value.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value <= 126 }),
              !value.contains("://") else { return "Check private report" }
        return value
    }

    mutating func reviewTelemetry(_ rows: [Row]) {
        for row in rows {
            for host in hosts(row) {
                let sha = deployment(row, host)
                let site = sha.flatMap { observation(host, $0, hours: 168) }
                for key in ["ga4","sentry"] {
                    guard let policy = row.telemetry?[host]?[key], ["required","disabled","optional"].contains(policy) else {
                        report.add(.telemetry, host, key, .incomplete, "No resolved policy. Check host role or redirect.")
                        continue
                    }
                    let data = key == "ga4" ? site?.ga4 : site?.sentry
                    let prefix = "\(policy) · \(sha ?? "unverified deployment")"
                    guard let data else {
                        report.add(.telemetry, host, key, policy == "required" ? .incomplete : .info,
                                   prefix + " · no unique current release observation")
                        continue
                    }
                    let signals = [("configuration", data.configured), ("transport", data.transport), ("receipt", data.receipt)]
                    let seen = signals.contains { $0.1 == true } || (data.pageViews ?? 0) > 0
                    let missing = signals.filter { $0.1 == nil }.map(\.0)
                    let failed = signals.filter { $0.1 == false }.map(\.0)
                    let status: Status
                    let reason: String
                    if policy == "disabled" {
                        status = seen ? .finding : .info
                        reason = seen ? "Unexpected instrumentation or collection" : "No collection observed"
                    } else if key == "ga4", let views = data.pageViews, views > 1 {
                        status = .finding
                        reason = "\(views) page views for one document"
                    } else if policy == "optional" && !seen {
                        status = .info
                        reason = "Optional service not observed"
                    } else if !failed.isEmpty {
                        status = .finding
                        reason = "Failed " + failed.joined(separator: ", ")
                    } else if !missing.isEmpty || data.pageViews == 0 {
                        status = .incomplete
                        reason = missing.isEmpty ? "No page view observed" : "Missing " + missing.joined(separator: ", ")
                    } else {
                        status = .verified
                        reason = "Configuration, transport and receipt matched"
                    }
                    func mark(_ v: Bool?) -> String { v.map { $0 ? "yes" : "no" } ?? "unknown" }
                    let stages = signals.map { "\($0.0)=\(mark($0.1))" }.joined(separator: " ")
                    report.add(.telemetry, host, key, status, "\(prefix) · \(site?.observed ?? "") · \(stages) · \(reason)")
                }
            }
        }
    }
}

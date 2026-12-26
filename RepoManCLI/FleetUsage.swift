import Foundation

extension FleetReview {
    /// Numeric aggregates only. The caller supplies current allowances, never billing credentials.
    struct Usage: Decodable {
        let provider, account, metric, unit: String
        let repo: String?
        let start, end, observed, kind: String
        let used: Double
        let limit, charge: Double?
        let currency: String?
        let representative: Bool?
        let complete: Bool?
    }

    struct Charge: Decodable {
        let provider, currency, start, end, observed: String
        let billed, effective: Double
    }

    mutating func reviewCharges(_ vendor: String) throws {
        let dates = ISO8601DateFormatter()
        var currencies = Set<String>()
        for charge in evidence.charges ?? [] where charge.provider == vendor {
            guard charge.currency.wholeMatch(of: #/[A-Z]{3}/#) != nil,
                  currencies.insert(charge.currency).inserted,
                  let start = dates.date(from: charge.start), let end = dates.date(from: charge.end),
                  let time = dates.date(from: charge.observed), start < end, end <= time,
                  charge.billed.isFinite, charge.effective.isFinite else { throw Self.malformed }
            guard fresh(charge.observed, hours: 26), now.timeIntervalSince(end) <= 48*3600 else {
                report.add(.costs, vendor, "charges", .incomplete, "Stale or future charges")
                continue
            }
            report.add(.costs, vendor + "/shared", "charges", .info,
                       "Shared subtotal in \(charge.currency) · \(charge.start) to \(charge.end) exclusive · observed \(charge.observed)",
                       ["billed": charge.billed, "effective": charge.effective])
        }
    }

    mutating func reviewCosts(selected: Set<String>) throws {
        let scoped = !options.repos.isEmpty || !options.hosts.isEmpty
        let dates = ISO8601DateFormatter()
        for vendor in Self.vendors where options.providers.isEmpty || options.providers.contains(vendor) {
            try reviewCharges(vendor)
            let inputs = (evidence.usage ?? []).filter { row in
                guard row.provider == vendor else { return false }
                guard let repo = row.repo?.lowercased() else { return true }
                return !options.excluded.contains(repo) && selected.contains(repo)
            }
            if !scoped && (evidence.usage ?? []).contains(where: { row in
                guard row.provider == vendor, let repo = row.repo?.lowercased() else { return false }
                return !options.excluded.contains(repo) && !selected.contains(repo)
            }) {
                report.add(.costs, vendor, "attribution", .incomplete, "Unverified project attribution withheld")
            }
            guard !inputs.isEmpty else {
                report.add(.costs, vendor, "usage", .incomplete, "No usage observations")
                continue
            }
            var seen = Set<[String]>()
            for row in inputs {
                guard [row.account, row.metric, row.unit].allSatisfy(Self.validName),
                      row.repo.map(Self.validName) ?? true, row.used.isFinite, row.used >= 0,
                      row.limit.map({ $0.isFinite && $0 >= 0 }) ?? true,
                      (row.charge == nil && row.currency == nil) ||
                        (row.charge?.isFinite == true && row.currency?.wholeMatch(of: #/[A-Z]{3}/#) != nil),
                      ["fixed", "rolling", "retained", "closed"].contains(row.kind),
                      let start = dates.date(from: row.start), let end = dates.date(from: row.end),
                      let observed = dates.date(from: row.observed), start < end, start <= observed,
                      (row.kind == "closed" ? end <= observed && row.limit == nil && row.representative != true : observed <= end),
                      seen.insert([row.account, row.repo?.lowercased() ?? "", row.metric, row.unit, dates.string(from: start),
                                   dates.string(from: end)]).inserted else { throw Self.malformed }
                let scope = "\(vendor)/\(row.account)/\(row.repo ?? "shared")"
                let window = "\(row.unit) · \(row.kind) \(row.start) to \(row.end) · observed \(row.observed)"
                guard observed <= now, now.timeIntervalSince(observed) <= 31*86400,
                      row.kind != "fixed" || end > now,
                      row.kind != "closed" || now.timeIntervalSince(end) <= 48*3600 else {
                    report.add(.costs, scope, row.metric, .incomplete, "Stale or future observation · " + window)
                    continue
                }
                var values = ["used": row.used]
                var notes: [String] = []
                var status = Status.verified
                if let charge = row.charge, let currency = row.currency {
                    values["charge"] = charge
                    notes.append("charge in \(currency)")
                }
                if let limit = row.limit {
                    values["limit"] = limit
                    values["remaining"] = limit - row.used
                    if limit > 0 {
                        let percent = row.used / limit * 100
                        guard percent.isFinite else { throw Self.malformed }
                        values["percent"] = percent
                        if percent >= 70 {
                            notes.append(percent >= 100 ? "allowance exhausted" : percent >= 90 ? "critical headroom" : "watch headroom")
                            status = .finding
                        }
                    } else if row.used > 0 {
                        status = .finding
                        notes.append("usage beyond zero allowance")
                    }
                    if row.kind == "fixed", row.representative == true, observed.timeIntervalSince(start) >= 86400 {
                        let forecast = row.used * end.timeIntervalSince(start) / observed.timeIntervalSince(start)
                        guard forecast.isFinite else { throw Self.malformed }
                        values["linearForecast"] = forecast
                        if forecast > limit {
                            status = .finding
                            notes.append("projected overage")
                        }
                    }
                } else {
                    notes.append("allowance unknown")
                    status = .incomplete
                }
                report.add(.costs, scope, row.metric, status, ([window] + notes).joined(separator: " · "), values)
            }
            if !inputs.contains(where: { $0.repo == nil }) {
                report.add(.costs, vendor, "shared", .incomplete, "No account totals supplied")
            }
            if inputs.contains(where: { $0.complete != true }) {
                report.add(.costs, vendor, "coverage", .incomplete, "Partial usage or charge coverage")
            }
            if scoped && !selected.isSubset(of: Set(inputs.compactMap { $0.repo?.lowercased() })) {
                report.add(.costs, vendor, "attribution", .incomplete, "Selected project attribution unavailable")
            }
        }
    }
}

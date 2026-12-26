import Foundation
import SwiftUI

/// The app only asks its own embedded CLI to evaluate the existing private snapshot.
private struct MaintenanceReport: Decodable, Sendable {
    struct Item: Decodable, Sendable {
        let scope, check, status, detail, area: String
    }
    struct Group: Decodable, Sendable {
        struct Member: Decodable, Sendable {
            let label, revision: String
            let files: [String]
            let head: String?
        }
        let audience, action, effect: String
        let members: [Member]
    }
    let eligible, held: Int
    let checked: String?
    let items: [Item]
    let decisions: [Group]

    static func read() throws -> Self {
        let job = Process()
        job.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/repoman")
        job.arguments = ["review", "all", "--exclude", "scummbench", "--format", "json"]
        job.standardInput = FileHandle.nullDevice
        job.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        job.standardOutput = pipe
        try job.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        job.waitUntilExit()
        guard job.terminationReason == .exit, [0, 1, 3].contains(job.terminationStatus) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

struct MaintenanceView: View {
    private enum Section: String, CaseIterable {
        case findings = "Findings", decisions = "Decisions", gaps = "Coverage gaps", verified = "Verified"
    }
    @State private var section = Section.findings
    @State private var report: MaintenanceReport?
    @State private var search = ""
    @State private var loading = true
    @State private var request = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Repository maintenance").font(.title2.bold())
                    if let report {
                        Text("\(report.eligible) eligible  ·  \(report.held) held  ·  \(report.checked ?? "No current snapshot")")
                            .foregroundStyle(Theme.secondary).monospacedDigit()
                    }
                }
                Spacer()
                Button { request = UUID() } label: { Label("Reload report", systemImage: "arrow.clockwise") }
                    .disabled(loading)
            }
            if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let report {
                let findings = report.items.filter { $0.status == "finding" }
                let gaps = report.items.filter { $0.status == "incomplete" }
                let verified = report.items.filter { $0.status == "verified" }
                HStack {
                    Picker("Show", selection: $section) {
                        ForEach(Section.allCases, id: \.self) { tab in
                            let count = switch tab {
                            case .findings: findings.count
                            case .decisions: report.decisions.count
                            case .gaps: gaps.count
                            case .verified: verified.count
                            }
                            Text("\(tab.rawValue)  \(count)").tag(tab)
                        }
                    }.labelsHidden().pickerStyle(.segmented)
                    TextField("Filter results", text: $search).frame(maxWidth: 210)
                }
                Divider()
                if section == .decisions {
                    let groups = report.decisions.filter {
                        matches([$0.action, $0.audience, $0.effect] + $0.members.map(\.label))
                    }
                    List {
                        if groups.isEmpty { Text("No matching review groups.") }
                        ForEach(groups.indices, id: \.self) { index in
                            let group = groups[index]
                            DisclosureGroup {
                                ForEach(group.members.indices, id: \.self) { i in
                                    let member = group.members[i]
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(member.label).bold()
                                        Text("Base \(member.revision)" + (member.head.map { "   PR \($0)" } ?? ""))
                                            .font(.caption.monospaced()).foregroundStyle(Theme.secondary)
                                        if !member.files.isEmpty { Text(member.files.joined(separator: ", ")).font(.caption) }
                                    }.textSelection(.enabled).padding(.vertical, 4)
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(group.action).bold()
                                    Text("\(group.members.count)  ·  \(group.audience)  ·  \(group.effect)")
                                        .foregroundStyle(Theme.secondary)
                                }.padding(.vertical, 6)
                            }
                        }
                    }
                } else {
                    let subset = section == .findings ? findings : section == .gaps ? gaps : verified
                    let visible = subset.filter { matches([$0.area, $0.scope, $0.check, $0.detail]) }
                    List {
                        if visible.isEmpty { Text("No matching results. Check coverage before relying on an empty list.") }
                        ForEach(visible.indices, id: \.self) { i in
                            let item = visible[i]
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(item.scope).bold()
                                    Text(item.check).foregroundStyle(Theme.secondary)
                                    Spacer()
                                    Text(item.area.capitalized).font(.caption).foregroundStyle(Theme.blue)
                                }
                                Text(item.detail).textSelection(.enabled)
                            }.padding(.vertical, 6)
                        }
                    }
                }
                Text("Read-only snapshot. Reload reads local evidence. Recheck live heads, checks and access before publishing.")
                    .font(.caption).foregroundStyle(Theme.secondary)
            } else {
                Text("Couldn’t validate the local report. Check the installed maintenance reader and its snapshot.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(22).background(Theme.background)
        .task(id: request) {
            loading = true
            let value = await Task.detached(priority: .utility) { try? MaintenanceReport.read() }.value
            guard !Task.isCancelled else { return }
            report = value
            if let value, !value.items.contains(where: { $0.status == "finding" }) {
                section = value.decisions.isEmpty ? .gaps : .decisions
            }
            loading = false
        }
    }

    private func matches(_ values: [String]) -> Bool {
        search.isEmpty || values.contains { $0.localizedCaseInsensitiveContains(search) }
    }
}

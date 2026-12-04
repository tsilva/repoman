import Combine
import Foundation

@MainActor
final class RepositoryInboxStore: ObservableObject {
    private static let starsPreference = "starredInboxTaskIDs"

    enum SidebarSort: String, CaseIterable {
        case openTasks = "Open todos", name = "Name"
    }

    enum TaskFilter: String, CaseIterable {
        case open = "Open", all = "All", starred = "Starred"
    }

    enum SidebarStatus: Equatable {
        case open(Int), missing, unavailable, loading

        var count: Int? {
            if case .open(let count) = self { return count }
            return nil
        }

        var description: String {
            switch self {
            case .open(let count): return "\(count.formatted()) open inbox \(count == 1 ? "todo" : "todos")"
            case .missing: return "No INBOX.md"
            case .unavailable: return "Inbox unavailable"
            case .loading: return "Reading inbox"
            }
        }
    }

    var sidebarStatuses: [String: SidebarStatus] {
        Dictionary(uniqueKeysWithValues: entries.map { entry in
            let status: SidebarStatus
            if let document = entry.document {
                status = .open(document.tasks.filter { !$0.isComplete }.count)
            } else {
                status = entry.missing ? .missing : .unavailable
            }
            return (entry.id, status)
        })
    }

    func sidebarRepositories(_ repositories: [RepositorySnapshot], search: String,
                             onlyOpen: Bool, sort: SidebarSort, ascending: Bool) -> [RepositorySnapshot] {
        let statuses = sidebarStatuses
        return repositories.filter {
            (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search))
                && (!onlyOpen || (statuses[$0.id]?.count ?? 0) > 0)
        }.sorted { lhs, rhs in
            if sort == .openTasks {
                let left = statuses[lhs.id]?.count ?? -1
                let right = statuses[rhs.id]?.count ?? -1
                if left != right { return ascending ? left < right : left > right }
            }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            if order == .orderedSame { return lhs.id < rhs.id }
            return sort == .name && !ascending ? order == .orderedDescending : order == .orderedAscending
        }
    }

    @Published var search = ""
    @Published var taskFilter: TaskFilter = .open
    @Published var expandedTaskIDs: Set<String> = []
    @Published var repositoryID: String?
    @Published var todoDrafts: [String: String] = [:]
    struct Entry: Identifiable, Sendable {
        let repositoryID: String
        let name: String
        var document: RepositoryInbox?
        var editable = false
        var error: String?
        var missing = false
        var id: String { repositoryID }
    }

    struct UndoEdit: Sendable {
        enum Kind: Sendable {
            case completion
            case addition
            case reorder([Int: Int])
        }

        let previous: RepositoryInbox
        let document: RepositoryInbox
        let kind: Kind
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var isSaving = false
    @Published private(set) var message: String?
    @Published private(set) var error: String?
    @Published private(set) var undoEdit: UndoEdit?
    @Published private(set) var recentlyCompleted: Set<String> = []
    @Published private var savedStars: Set<String>
    @Published private var demoStars: Set<String> = []
    private let defaults: UserDefaults
    private var starsObserver: AnyCancellable?
    private var refreshID = UUID()
    private var demo = false
    private var policyCheckedAt: [String: Date] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        savedStars = Set(defaults.stringArray(forKey: Self.starsPreference) ?? [])
        starsObserver = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    let latest = self.readSavedStars()
                    if latest != self.savedStars { self.savedStars = latest }
                }
            }
    }

    func isStarred(_ task: RepositoryInboxTask, entry: Entry) -> Bool {
        (demo ? demoStars : savedStars).contains(starKey(task, in: entry.id))
    }

    func visibleTasks(in entry: Entry) -> [RepositoryInboxTask] {
        (entry.document?.tasks ?? []).filter { task in
            guard search.isEmpty || "\(entry.name) \(task.title) \(task.notes)".localizedCaseInsensitiveContains(search) else {
                return false
            }
            switch taskFilter {
            case .open: return !task.isComplete || recentlyCompleted.contains("\(entry.id):\(task.id)")
            case .all: return true
            case .starred: return isStarred(task, entry: entry)
            }
        }
    }

    func toggleStar(_ task: RepositoryInboxTask, entry: Entry) {
        guard !isSaving, let revision = entry.document?.revision,
              entries.contains(where: { $0.id == entry.id && $0.document?.revision == revision }) else { return }
        let key = starKey(task, in: entry.id)
        updateStars { stars in
            if stars.remove(key) == nil { stars.insert(key) }
        }
    }

    func refresh(repositories: [RepositorySnapshot], demo: Bool, force: Bool = false) async {
        guard !isSaving else { return }
        let token = UUID()
        refreshID = token
        self.demo = demo
        isRefreshing = true
        defer { if refreshID == token { isRefreshing = false } }
        if demo {
            if repositories.isEmpty { entries = []; return }
            if entries.isEmpty {
                entries = Self.demoEntries(repositories)
                recentlyCompleted = Set(entries.flatMap { entry in
                    (entry.document?.tasks ?? []).filter(\.isComplete).map { "\(entry.id):\($0.id)" }
                })
            }
            return
        }
        let previous = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let checkedAt = force ? [:] : policyCheckedAt
        let values = await withTaskGroup(of: Entry.self, returning: [Entry].self) { group in
            var pending = repositories.makeIterator()
            func enqueue(_ repository: RepositorySnapshot) {
                group.addTask(priority: .utility) {
                    var entry = Entry(repositoryID: repository.id, name: repository.name)
                    do {
                        let document = try RepositoryInboxFile.read(at: repository.url)
                        entry.document = document
                        if let old = previous[repository.id], old.document?.revision == document.revision,
                           let checked = checkedAt[repository.id], Date().timeIntervalSince(checked) < 60 {
                            entry.editable = old.editable
                        } else {
                            entry.editable = RepositoryInboxFile.editingAllowed(at: repository.url)
                        }
                    } catch RepositoryInboxError.missing {
                        entry.missing = true
                        entry.editable = true
                    }
                    catch { entry.error = error.localizedDescription }
                    return entry
                }
            }
            for _ in 0..<4 { if let repository = pending.next() { enqueue(repository) } }
            var result: [Entry] = []
            for await entry in group {
                guard !Task.isCancelled else { group.cancelAll(); break }
                result.append(entry)
                if let repository = pending.next() { enqueue(repository) }
            }
            return result
        }
        guard !Task.isCancelled, refreshID == token, !isSaving else { return }
        entries = values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if force { error = nil; message = nil }
        policyCheckedAt = Dictionary(uniqueKeysWithValues: entries.map {
            let old = previous[$0.id]
            let checked = checkedAt[$0.id]
            let reused = old?.document?.revision == $0.document?.revision && checked.map { Date().timeIntervalSince($0) < 60 } == true
            return ($0.id, reused ? checked! : Date())
        })
        if let undoEdit, !entries.contains(where: { $0.document?.revision == undoEdit.document.revision && $0.id == undoEdit.document.repositoryURL.path }) {
            self.undoEdit = nil
        }
    }

    func setComplete(_ complete: Bool, task: RepositoryInboxTask, entry: Entry) async {
        guard !isSaving, entry.editable, let document = entry.document,
              entries.contains(where: { $0.id == entry.id && $0.document?.revision == document.revision }) else { return }
        isSaving = true
        // A refresh that started before this edit must not republish an older snapshot.
        refreshID = UUID()
        isRefreshing = false
        error = nil
        defer { isSaving = false }
        do {
            let updated: RepositoryInbox
            if demo {
                updated = try document.settingComplete(complete, task: task)
            } else {
                updated = try await Task.detached(priority: .userInitiated) {
                    try RepositoryInboxFile.setComplete(complete, task: task, in: document)
                }.value
            }
            guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
            entries[index].document = updated
            let key = "\(entry.id):\(task.id)"
            if complete { recentlyCompleted.insert(key) } else { recentlyCompleted.remove(key) }
            undoEdit = UndoEdit(previous: document, document: updated, kind: .completion)
            message = demo ? "Sample change · \(entry.name)/INBOX.md" : "Saved to \(entry.name)/INBOX.md"
        } catch {
            self.error = error.localizedDescription
            message = nil
            undoEdit = nil
        }
    }

    func addTodo(_ title: String, entry: Entry) async -> Bool {
        guard repositoryID == entry.id, !isSaving, entry.editable else { return false }
        guard let index = entries.firstIndex(where: {
            $0.id == entry.id && $0.editable && $0.missing == entry.missing && $0.document?.revision == entry.document?.revision
        }) else {
            error = RepositoryInboxError.changed.localizedDescription
            message = nil
            return false
        }
        isSaving = true
        refreshID = UUID()
        isRefreshing = false
        error = nil
        defer { isSaving = false }
        do {
            let document = try entry.document ?? RepositoryInbox.empty(at: URL(fileURLWithPath: entry.id, isDirectory: true))
            let updated = demo ? try document.addingTodo(title) : try await Task.detached(priority: .userInitiated) {
                if entry.missing { return try RepositoryInboxFile.createAddingTodo(title, at: document.repositoryURL) }
                return try RepositoryInboxFile.addTodo(title, in: document)
            }.value
            entries[index].document = updated
            entries[index].missing = false
            let mapping = Dictionary(uniqueKeysWithValues: zip(document.tasks, updated.tasks.dropFirst()).map { ($0.id, $1.id) })
            remapTaskState(entryID: entry.id, mapping: mapping, from: document, to: updated)
            undoEdit = UndoEdit(previous: document, document: updated, kind: .addition)
            message = demo ? "Sample todo added" : "Added todo to \(entry.name)/INBOX.md"
            return true
        } catch {
            self.error = error.localizedDescription
            message = nil
            return false
        }
    }

    func undo() async {
        guard let edit = undoEdit,
              let entry = entries.first(where: { $0.id == edit.document.repositoryURL.path }),
              entry.document?.revision == edit.document.revision else {
            undoEdit = nil
            error = "The inbox changed. Refresh before making another edit."
            return
        }
        guard !isSaving else { return }
        isSaving = true
        refreshID = UUID()
        isRefreshing = false
        defer { isSaving = false }
        do {
            let restored = demo ? edit.previous : try await Task.detached(priority: .userInitiated) {
                switch edit.kind {
                case .completion: return try RepositoryInboxFile.undo(previous: edit.previous, current: edit.document)
                case .addition: return try RepositoryInboxFile.undoAddition(previous: edit.previous, current: edit.document)
                case .reorder: return try RepositoryInboxFile.undoMove(previous: edit.previous, current: edit.document)
                }
            }.value
            if let index = entries.firstIndex(where: { $0.id == entry.id }) { entries[index].document = restored }
            switch edit.kind {
            case .completion:
                recentlyCompleted = recentlyCompleted.filter { !$0.hasPrefix(entry.id + ":") }
            case .addition:
                let mapping = Dictionary(uniqueKeysWithValues: zip(edit.document.tasks.dropFirst(), restored.tasks).map { ($0.id, $1.id) })
                remapTaskState(entryID: entry.id, mapping: mapping, from: edit.document, to: restored)
            case .reorder(let movedTaskIDs):
                let inverse = Dictionary(uniqueKeysWithValues: movedTaskIDs.map { ($0.value, $0.key) })
                remapTaskState(entryID: entry.id, mapping: inverse, from: edit.document, to: restored)
            }
            undoEdit = nil
            error = nil
            message = demo ? "Sample change undone" : "Change undone"
        } catch { self.error = error.localizedDescription; undoEdit = nil; message = nil }
    }

    func clearRecentCompletions() { recentlyCompleted = [] }

    func move(_ task: RepositoryInboxTask, relativeTo target: RepositoryInboxTask, after: Bool, entry: Entry) async {
        guard !isSaving, entry.editable, let document = entry.document,
              entries.contains(where: { $0.id == entry.id && $0.document?.revision == document.revision }) else { return }
        isSaving = true
        refreshID = UUID()
        isRefreshing = false
        error = nil
        defer { isSaving = false }
        do {
            let order = try document.taskOrder(moving: task, relativeTo: target, after: after)
            guard order != document.tasks else { return }
            let updated: RepositoryInbox
            if demo {
                updated = try document.moving(task, relativeTo: target, after: after)
            } else {
                updated = try await Task.detached(priority: .userInitiated) {
                    try RepositoryInboxFile.move(task, relativeTo: target, after: after, in: document)
                }.value
            }
            guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
            entries[index].document = updated
            let mapping = Dictionary(uniqueKeysWithValues: zip(order, updated.tasks).map { ($0.id, $1.id) })
            remapTaskState(entryID: entry.id, mapping: mapping, from: document, to: updated)
            undoEdit = UndoEdit(previous: document, document: updated, kind: .reorder(mapping))
            message = demo ? "Sample order changed · \(entry.name)/INBOX.md" : "Order saved to \(entry.name)/INBOX.md"
        } catch {
            self.error = error.localizedDescription
            message = nil
            undoEdit = nil
        }
    }

    private func remapTaskState(entryID: String, mapping: [Int: Int], from before: RepositoryInbox, to after: RepositoryInbox) {
        let keys = Dictionary(uniqueKeysWithValues: mapping.map { ("\(entryID):\($0.key)", "\(entryID):\($0.value)") })
        let survivingIDs = Set(mapping.values)
        let removed = before.tasks.filter { mapping[$0.id] == nil }
        let inserted = after.tasks.filter { !survivingIDs.contains($0.id) }
        let removedKeys = removed.map { "\(entryID):\($0.id)" }
        let insertedKeys = inserted.map { "\(entryID):\($0.id)" }
        expandedTaskIDs = Set(expandedTaskIDs.subtracting(removedKeys).map { keys[$0] ?? $0 }).subtracting(insertedKeys)
        recentlyCompleted = Set(recentlyCompleted.subtracting(removedKeys).map { keys[$0] ?? $0 }).subtracting(insertedKeys)

        // Inserting or moving identical tasks can change their occurrence numbers.
        let destinations = Dictionary(uniqueKeysWithValues: after.tasks.map { ($0.id, $0) })
        let movedStars = before.tasks.compactMap { task -> (String, String)? in
            guard let destinationID = mapping[task.id], let destination = destinations[destinationID],
                  task.starID != destination.starID else { return nil }
            return (starKey(task, in: entryID), starKey(destination, in: entryID))
        }
        let replacedStarKeys = (removed + inserted).map { starKey($0, in: entryID) } + movedStars.map(\.0)
        guard !replacedStarKeys.isEmpty else { return }
        updateStars { stars in
            let previous = stars
            stars.subtract(replacedStarKeys)
            for (from, to) in movedStars {
                if previous.contains(from) { stars.insert(to) }
                else { stars.remove(to) }
            }
        }
    }

    private func starKey(_ task: RepositoryInboxTask, in repositoryID: String) -> String {
        "\(repositoryID):\(task.starID)"
    }

    private func readSavedStars() -> Set<String> {
        Set(defaults.stringArray(forKey: Self.starsPreference) ?? [])
    }

    private func updateStars(_ change: (inout Set<String>) -> Void) {
        let previous = demo ? demoStars : readSavedStars()
        var stars = previous
        change(&stars)
        if demo {
            if stars != demoStars { demoStars = stars }
        } else {
            if stars != previous { defaults.set(stars.sorted(), forKey: Self.starsPreference) }
            if stars != savedStars { savedStars = stars }
        }
    }

    private static func demoEntries(_ repositories: [RepositorySnapshot]) -> [Entry] {
        let examples = [
            "agentbridge": "- [ ] Improve keyboard navigation. " + String(repeating: "Earlier checks and [reference notes](https://example.com/guide) provide context without changing the task. ", count: 16) + "\n- [ ] Add loading state\n",
            "modelarchviz": "- [ ] Clarify empty graph state\n\nExplain why no graph is visible and help the user take the next step.\n\n- Keep the selected model visible.\n- Offer a clear way to reset filters.\n\n- [ ] Improve export preview\n",
            "papertrail": "- [ ] Support multiline notes\n- [ ] Check timezone handling\n",
            "repoman": "- [ ] Refine repository filtering\n- [x] Fix toolbar spacing\n"
        ]
        return repositories.map { repository in
            let document = examples[repository.name].flatMap {
                try? RepositoryInbox(repositoryURL: repository.url, source: Data(("# Inbox\n\n## Todos\n\n" + $0).utf8))
            }
            return Entry(repositoryID: repository.id, name: repository.name, document: document,
                         editable: true, missing: document == nil)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

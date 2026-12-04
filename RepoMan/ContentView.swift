import AppKit
import CoreText
import SwiftUI

private enum RepositoryOverview: String, CaseIterable {
    case repositories = "Repositories", traffic = "Traffic", inboxes = "Inboxes"
}

/// Read-only Git activity survives independently of synchronization tools.
struct RepositoryGitStatus: View {
    let repository: RepositorySnapshot
    var body: some View {
        HStack(spacing: 8) {
            if let count = repository.behind, count > 0 { countLabel("↓", count, color: Theme.blue, title: "commits behind local upstream ref", provisional: !repository.hasFreshRemoteComparison) }
            if let count = repository.ahead, count > 0 { countLabel("↑", count, color: Theme.blue, title: "commits ahead of local upstream ref", provisional: !repository.hasFreshRemoteComparison) }
            if repository.changedFileCount > 0 { countLabel("●", repository.changedFileCount, color: Theme.amber, title: "changed files") }
        }.font(.system(size: 11)).monospacedDigit().fixedSize()
    }
    private func countLabel(_ symbol: String, _ count: Int, color: Color, title: String, provisional: Bool = false) -> some View {
        HStack(spacing: 3) {
            Text(symbol).foregroundStyle(color)
            Text(count.formatted() + (provisional ? "?" : "")).foregroundStyle(Theme.secondary)
        }
        .help("\(count) \(title)" + (provisional ? "; remote freshness unknown" : ""))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(count) \(title)" + (provisional ? "; provisional, remote freshness unknown" : ""))
    }
}

struct ContentView: View {
    private static let brandIcon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
        .flatMap { NSImage(contentsOf: $0) }
    @ObservedObject private var updater = AppUpdateController.shared
    @EnvironmentObject private var store: RepositoryStore
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var search = ""
    @State private var showsRepositoryChanges = false
    @StateObject private var websiteTraffic = WebsiteTrafficStore()
    @StateObject private var inboxes = RepositoryInboxStore()
    @State private var overview: RepositoryOverview = ProcessInfo.processInfo.arguments.contains("--inboxes") ? .inboxes
        : (ProcessInfo.processInfo.arguments.contains("--traffic") ? .traffic : .repositories)
    private var showsTraffic: Bool { overview == .traffic }
    @AppStorage("repositoryFilter") private var repositoryFilter: RepositoryFilter = .all
    @AppStorage("repositorySort") private var repositorySort: RepositorySort = .name
    @AppStorage("repositorySortAscending") private var sortAscending = true
    @AppStorage("sortStarredRepositoriesFirst") private var sortStarredFirst = true
    @AppStorage("inboxSidebarOnlyOpen") private var inboxSidebarOnlyOpen = false
    @AppStorage("inboxSidebarSort") private var inboxSidebarSort: RepositoryInboxStore.SidebarSort = .openTasks
    @AppStorage("inboxSidebarSortAscending") private var inboxSidebarSortAscending = false
    @AppStorage("sidebarWidth") private var sidebarWidth = 340.0
    @AppStorage("sidebarVisible") private var sidebarVisible = true
    @FocusState private var searchFocused: Bool

    @State private var toolbarLeadingInset: CGFloat = 96

    init(initialTraffic: Bool? = nil, inboxes: RepositoryInboxStore? = nil) {
        _inboxes = StateObject(wrappedValue: inboxes ?? RepositoryInboxStore())
        if let initialTraffic { _overview = State(initialValue: initialTraffic ? .traffic : .repositories) }
    }

    var body: some View {
        GeometryReader { geometry in
            let resizeHandleWidth: CGFloat = 9
            let maximumSidebarWidth = min(520, max(280, geometry.size.width - 800 - resizeHandleWidth))
            let visibleSidebarWidth = min(maximumSidebarWidth, max(280, sidebarWidth))
            HStack(spacing: 0) {
                if sidebarVisible {
                    sidebar
                        .frame(width: visibleSidebarWidth)
                    SidebarResizeHandle(width: visibleSidebarWidth, maximumWidth: maximumSidebarWidth) { width in
                        sidebarWidth = min(maximumSidebarWidth, max(280, width))
                    }
                    .frame(width: resizeHandleWidth)
                    .background {
                        HStack(spacing: 0) {
                            SidebarBackground()
                            Theme.background
                        }
                        .overlay {
                            Rectangle()
                                .fill(Theme.border.opacity(0.75))
                                .frame(width: 1)
                        }
                        .ignoresSafeArea(.container, edges: .top)
                    }
                }
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.background, ignoresSafeAreaEdges: [])
            }
            .background {
                TitleBarWindowZoom()
                ToolbarPositionReader { leadingInset in
                    if abs(toolbarLeadingInset - leadingInset) > 0.5 {
                        toolbarLeadingInset = leadingInset
                    }
                }
            }
            .toolbar {
                ToolbarItem(id: "repository-topbar", placement: .navigation) {
                    if overview != .repositories {
                        trafficNavigationBar(sidebarWidth: visibleSidebarWidth)
                    } else {
                        topBar(sidebarWidth: visibleSidebarWidth)
                    }
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible)
                ToolbarItem(id: "repository-actions", placement: .primaryAction) {
                    topBar(sidebarWidth: visibleSidebarWidth, actionsOnly: true)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .font(.system(size: 12))
        .toolbar(removing: .title)
        .containerBackground(.clear, for: .window)
        .toolbarBackground(Theme.topBar.opacity(reduceTransparency ? 1 : 0.98), for: .windowToolbar)
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .focusedSceneValue(\.websiteTrafficRefresh, showsTraffic && websiteTraffic.repository != nil ? {
            Task { await websiteTraffic.refresh(demo: store.isDemo, force: true) }
        } : nil)
        .onAppear { store.start() }
        .onChange(of: GA4TrafficConfiguration.repositoryKey(for: store.selectedRepository?.remoteURL), initial: true) { _, key in
            websiteTraffic.repository = key
        }
        .onChange(of: store.repositories.map(\.id)) { _, ids in
            if let selected = inboxes.repositoryID, !ids.contains(selected) { inboxes.repositoryID = nil }
        }
        .alert("RepoMan Update", isPresented: Binding(get: { updater.errorMessage != nil },
                                                     set: { if !$0 { updater.errorMessage = nil } })) {
            Button("OK", role: .cancel) { updater.errorMessage = nil }
        } message: { Text(updater.errorMessage ?? "") }
    }

    private func trafficNavigationBar(sidebarWidth: CGFloat) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(nsImage: Self.brandIcon ?? NSApplication.shared.applicationIconImage)
                    .resizable().interpolation(.high).frame(width: 24, height: 24)
                Text("RepoMan").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.primary)
                if sidebarVisible { Spacer(minLength: 0) }
            }
            .frame(width: sidebarVisible ? max(120, sidebarWidth - toolbarLeadingInset + 9) : 120)
            ToolbarActionButton(symbol: "sidebar.left", title: sidebarVisible ? "Hide sidebar" : "Show sidebar") {
                sidebarVisible.toggle()
            }
            overviewModePicker
        }
        .frame(height: 36)
    }

    private var overviewModePicker: some View {
        HStack(spacing: 2) {
                    ForEach(RepositoryOverview.allCases, id: \.self) { mode in
                        Button { overview = mode } label: {
                            Text(mode.rawValue)
                                .font(.system(size: 12, weight: overview == mode ? .medium : .regular))
                                .foregroundStyle(overview == mode ? Theme.primary : Theme.secondary)
                                .frame(width: mode == .repositories ? 94 : 72, height: 26)
                                .background(overview == mode ? Theme.selection : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                        .accessibilityAddTraits(overview == mode ? [.isSelected] : [])
                        .accessibilityIdentifier("overview-\(mode.rawValue.lowercased())")
            }
        }
        .padding(2).overlay(RoundedRectangle(cornerRadius: 7).stroke(Theme.border))
        .accessibilityIdentifier("overview-mode-picker")
    }

    private func topBar(sidebarWidth: CGFloat, actionsOnly: Bool = false) -> some View {
        HStack(spacing: 0) {
            if !actionsOnly {
            HStack(spacing: 8) {
                Image(nsImage: Self.brandIcon ?? NSApplication.shared.applicationIconImage)
                    .resizable().interpolation(.high)
                    .frame(width: 24, height: 24).accessibilityHidden(true)
                Text("RepoMan")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.primary)
                    .fixedSize()
                if sidebarVisible {
                    Spacer(minLength: 12)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("repoman-titlebar-brand")
            .frame(width: sidebarVisible ? max(0, sidebarWidth - toolbarLeadingInset) : 120)
            .padding(.trailing, sidebarVisible ? 9 : 12)
            }

            HStack(spacing: 12) {
                if !actionsOnly {
                ToolbarActionButton(
                    symbol: "sidebar.left",
                    title: sidebarVisible ? "Hide sidebar" : "Show sidebar"
                ) {
                    sidebarVisible.toggle()
                }
                .accessibilityValue(sidebarVisible ? "Visible" : "Hidden")
                overviewModePicker
                if overview == .repositories, let repository = store.selectedRepository {
                    Text(repository.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(repository.name)
                        .frame(maxWidth: min(180, ceil((repository.name as NSString).size(
                            withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)]
                        ).width)), alignment: .leading)
                        .layoutPriority(0)
                    if !repository.branch.isEmpty {
                        Text("/")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.secondary)
                            .accessibilityHidden(true)
                        branchMenu(repository)
                    }
                } else if overview == .repositories {
                    Text("RepoMan")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.primary)
                }
                }
                if actionsOnly {
                if !sidebarVisible { AppUpdateButton() }
                if showsTraffic {
                    ToolbarActionButton(symbol: "arrow.clockwise", title: "Refresh website traffic", isRotating: websiteTraffic.isRefreshing) {
                        Task { await websiteTraffic.refresh(demo: store.isDemo, force: true) }
                    }
                    .disabled(websiteTraffic.repository == nil || websiteTraffic.isRefreshing)
                    .accessibilityIdentifier("refresh-website-traffic-button")
                } else if overview == .inboxes {
                    ToolbarActionButton(symbol: "arrow.clockwise", title: "Refresh inboxes", isRotating: inboxes.isRefreshing) {
                        Task { await inboxes.refresh(repositories: store.repositories, demo: store.isDemo, force: true) }
                    }
                    .disabled(inboxes.isRefreshing || inboxes.isSaving)
                    .accessibilityIdentifier("refresh-inboxes-button")
                } else {
                if let repository = store.selectedRepository {
                    if let github = GitHubCI.repository(repository.remoteURL),
                       let url = URL(string: "https://github.com/\(github.owner)/\(github.name)") {
                        ToolbarActionButton(asset: "GitHub", title: "Open on GitHub") {
                            NSWorkspace.shared.open(url)
                        }
                        .accessibilityIdentifier("open-on-github-button")
                    }
                }
                ToolbarActionButton(symbol: "folder", title: "Open in Finder") {
                    if let repository = store.selectedRepository {
                        NSWorkspace.shared.open(repository.url)
                    }
                }
                .disabled(store.selectedRepository == nil)
                ToolbarActionButton(symbol: "terminal", title: "Open in Terminal") {
                    store.openSelectedRepositoryInTerminal()
                }
                .disabled(store.selectedRepository == nil)
                ToolbarActionButton(icon: .ide, title: "Open in Cursor") {
                    store.openSelectedRepositoryInCursor()
                }
                .disabled(store.selectedRepository == nil)
                .accessibilityIdentifier("open-in-cursor-button")
                ToolbarActionButton(
                    icon: .diff,
                    title: showsRepositoryChanges ? "Hide uncommitted changes" : "Show uncommitted changes"
                ) {
                    showsRepositoryChanges.toggle()
                }
                .disabled(store.selectedRepository == nil)
                .accessibilityValue(showsRepositoryChanges ? "Visible" : "Hidden")
                .accessibilityIdentifier("repository-changes-button")
                Rectangle().fill(Theme.border).frame(width: 1, height: 20)
                ToolbarIconMenu(symbol: "ellipsis", title: "Repository options", value: "") {
                    repositoryOptions
                }
                }
                }
            }
            .padding(.leading, !actionsOnly && sidebarVisible ? 24 : 0)
        }
        .frame(height: 36)
    }

    private var repositoryListMenus: some View {
        HStack(spacing: 6) {
            if overview == .inboxes {
                ToolbarIconMenu(symbol: "line.3.horizontal.decrease", title: "Filter inbox repositories",
                                value: inboxSidebarOnlyOpen ? "With open todos" : "All repositories",
                                isActive: inboxSidebarOnlyOpen) {
                    Picker("Filter inbox repositories", selection: $inboxSidebarOnlyOpen) {
                        Text("All repositories").tag(false)
                        Text("With open todos").tag(true)
                    }
                    .pickerStyle(.inline).labelsHidden()
                }
                .accessibilityIdentifier("inbox-sidebar-filter")
                ToolbarIconMenu(symbol: "arrow.up.arrow.down", title: "Sort inbox repositories",
                                value: "\(inboxSidebarSort.rawValue), \(inboxSidebarSortAscending ? "ascending" : "descending")") {
                    starredRepositoriesSortOption
                    ForEach(RepositoryInboxStore.SidebarSort.allCases, id: \.self) { sort in
                        Button {
                            if inboxSidebarSort != sort {
                                inboxSidebarSort = sort
                                inboxSidebarSortAscending = sort == .name
                            }
                        } label: { menuChoice(sort.rawValue, isSelected: inboxSidebarSort == sort) }
                    }
                    Divider()
                    Button { inboxSidebarSortAscending = true } label: {
                        menuChoice("Ascending", isSelected: inboxSidebarSortAscending)
                    }
                    Button { inboxSidebarSortAscending = false } label: {
                        menuChoice("Descending", isSelected: !inboxSidebarSortAscending)
                    }
                }
                .accessibilityIdentifier("inbox-sidebar-sort")
                ToolbarActionButton(symbol: "arrow.clockwise", title: "Refresh inboxes", isRotating: inboxes.isRefreshing) {
                    Task { await inboxes.refresh(repositories: store.repositories, demo: store.isDemo, force: true) }
                }
                .disabled(inboxes.isRefreshing || inboxes.isSaving)
            } else {
            ToolbarIconMenu(
                symbol: "line.3.horizontal.decrease",
                title: "Filter repositories",
                value: repositoryFilter.rawValue,
                isActive: repositoryFilter != .all
            ) {
                Picker("Filter repositories", selection: $repositoryFilter) {
                    ForEach(RepositoryFilter.allCases, id: \.self) { filter in
                        Text(filter.rawValue).tag(filter)
                        if filter == .all || filter == .needsAttention {
                            Divider()
                        }
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            ToolbarIconMenu(
                symbol: "arrow.up.arrow.down",
                title: "Sort repositories",
                value: "\(repositorySort.rawValue), \(sortAscending ? "ascending" : "descending")"
            ) {
                starredRepositoriesSortOption
                ForEach(RepositorySort.allCases, id: \.self) { sort in
                    Button {
                        if repositorySort != sort {
                            repositorySort = sort
                            sortAscending = sort == .name
                        }
                    } label: {
                        menuChoice(sort.rawValue, isSelected: repositorySort == sort)
                    }
                }
                Divider()
                Button { sortAscending = true } label: {
                    menuChoice("Ascending", isSelected: sortAscending)
                }
                Button { sortAscending = false } label: {
                    menuChoice("Descending", isSelected: !sortAscending)
                }
            }
            ToolbarActionButton(
                symbol: "arrow.clockwise",
                title: "Refresh repository overview",
                isRotating: store.isFetching || store.isScanning
            ) {
                store.refreshAll()
            }
            .disabled(store.folder == nil || store.isFetching || store.isScanning)
            .accessibilityIdentifier("refresh-all-repositories-button")
            }
        }
    }

    private func branchMenu(_ repository: RepositorySnapshot) -> some View {
        let hasBranches = !repository.staleBranches.isEmpty

        return HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.branch")
                .fixedSize()
            Text(repository.branch)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            if hasBranches {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.secondary)
                    .fixedSize()
                    .padding(.leading, 2)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(Theme.primary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.trailing, hasBranches ? 3 : 0)
        .frame(maxWidth: min(120, ceil((repository.branch as NSString).size(
            withAttributes: [.font: NSFont.systemFont(ofSize: 12)]
        ).width) + (hasBranches ? 46 : 22)), alignment: .leading)
        .frame(height: 28)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Current branch")
        .accessibilityValue(repository.branch)
        .accessibilityHidden(hasBranches)
        // Cover the entire label, including its padding and chevron, with one native control.
        .overlay {
            if hasBranches {
                BranchMenuTrigger(branch: repository.branch, staleBranches: repository.staleBranches)
            }
        }
    }

    @ViewBuilder
    private var starredRepositoriesSortOption: some View {
        Toggle("Starred first", isOn: $sortStarredFirst)
        Divider()
    }

    private var filteredRepositories: [RepositorySnapshot] {
        if overview == .inboxes {
            return inboxes.sidebarRepositories(store.repositories, search: search, onlyOpen: inboxSidebarOnlyOpen,
                                               sort: inboxSidebarSort, ascending: inboxSidebarSortAscending)
        }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = store.repositories.filter { repository in
            guard query.isEmpty || repository.name.localizedCaseInsensitiveContains(query) else { return false }
            if repositoryFilter != .needsAttention || store.loadingRepositoryIDs.contains(repository.id) { return true }
            let counts = store.issueStatusCounts(in: repository)
            return counts[.finding, default: 0] > 0 || counts[.incomplete, default: 0] > 0
        }
        if repositorySort == .name, sortAscending, !store.isDemo { return candidates }
        return repositorySort.repositories(candidates, ascending: sortAscending) { repository in
            store.counts(for: repository).map { ($0.stars, $0.forks) }
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(Theme.secondary)
                    TextField("Search repos...", text: $search)
                        .textFieldStyle(.plain)
                        .foregroundStyle(Theme.primary)
                        .focused($searchFocused)
                        .accessibilityLabel("Search repositories")
                }
                .font(.system(size: 11.5))
                .padding(.horizontal, 12)
                .frame(height: 34)
                .background(Theme.field, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(searchFocused ? Theme.secondary : Theme.border, lineWidth: 1))
                repositoryListMenus
            }
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 12)

            if let error = store.errorMessage, !store.repositories.isEmpty {
                Text(error)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.amber)
                    .lineLimit(2)
                    .help(error)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
            }

            if overview == .inboxes {
                Button {
                    inboxes.repositoryID = nil
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "tray.full")
                        Text("All repositories").fontWeight(.medium)
                        Spacer()
                    }
                    .padding(.horizontal, 14).frame(height: 36)
                    .background((inboxes.repositoryID == nil) ? Theme.selection : .clear, in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(Theme.primary)
                .padding(.horizontal, 14).padding(.bottom, 6)
                .accessibilityIdentifier("inbox-all-repositories")
            }

            repositoryList

            if updater.available != nil {
                HStack(spacing: 12) {
                    AppUpdateButton()
                    VStack(alignment: .leading, spacing: 3) {
                        Text(updater.phase ?? "Update available")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.primary)
                        Text(updater.phase == nil ? "Install \(updater.available?.version ?? "") and restart" : "RepoMan will reopen automatically")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }

            HStack(spacing: 8) {
                Button { store.chooseFolder() } label: {
                    Text(store.folder?.abbreviatedPath ?? "Choose a folder…")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .help("Choose monitored folder")

                SettingsLink {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14))
                        .foregroundStyle(Theme.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Settings (⌘,)")
                .accessibilityLabel("Open settings")
            }
            .padding(.leading, 24)
            .padding(.trailing, 16)
            .frame(height: 40)
            .overlay(alignment: .top) {
                Rectangle().fill(Theme.border).frame(height: 1)
            }
        }
        .frame(maxHeight: .infinity)
        .background { SidebarBackground() }
    }

    @ViewBuilder
    private var repositoryList: some View {
        let filtered = filteredRepositories
        let repositories = sortStarredFirst
            ? RepositorySort.starredFirst(filtered, starredIDs: store.starredRepositoryIDs) : filtered
        let inboxStatuses = overview == .inboxes ? inboxes.sidebarStatuses : nil
        if !repositories.isEmpty {
            NativeRepositoryList(
                rows: repositories.map {
                    RepositoryListRow(repository: $0, isLoading: store.loadingRepositoryIDs.contains($0.id),
                                      checkProgress: store.repositoryCheckProgress[$0.id], githubCounts: store.counts(for: $0),
                                      inboxStatus: inboxStatuses == nil ? nil : (inboxStatuses?[$0.id] ?? .loading),
                                      isStarred: store.starredRepositoryIDs.contains($0.id))
                },
                selectedPath: overview == .inboxes ? inboxes.repositoryID : store.selectedPath,
                statusCounts: { store.issueStatusCounts(in: $0) },
                onToggleStar: { store.toggleStar(for: $0) },
                onSelect: { repository in
                    switch overview {
                    case .repositories, .traffic:
                        store.select(repository)
                    case .inboxes:
                        inboxes.repositoryID = repository.id
                    }
                }
            )
        } else {
            DashboardScrollView {
                VStack(spacing: 0) {
                    if !store.repositories.isEmpty {
                        Text("No matching repositories")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.secondary)
                            .padding(20)
                        if overview == .inboxes ? inboxSidebarOnlyOpen : repositoryFilter != .all {
                            Button("Clear filter") {
                                if overview == .inboxes { inboxSidebarOnlyOpen = false }
                                else { repositoryFilter = .all }
                            }
                                .buttonStyle(.plain)
                                .foregroundStyle(Theme.blue)
                                .padding(.bottom, 12)
                        }
                    } else if store.folder != nil, !store.isScanning {
                        Text("No Git repositories found in this folder.")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.secondary)
                            .padding(20)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder
    private func menuChoice(_ title: String, isSelected: Bool) -> some View {
        if isSelected {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }

    @ViewBuilder
    private var repositoryOptions: some View {
        Button("Choose Folder…", systemImage: "folder.badge.plus") { store.chooseFolder() }
        Button("Refresh Overview", systemImage: "arrow.clockwise") { store.refreshAll() }
            .disabled(store.folder == nil || store.isScanning || store.isFetching)
        SettingsLink {
            Label("Settings…", systemImage: "gearshape")
        }
        if let repository = store.selectedRepository, !(store.ignoredChecks[repository.id] ?? []).isEmpty {
            Button("Restore ignored checks") { store.restoreChecks(for: repository) }
        }
        if let repository = store.selectedRepository,
           let remoteURL = repository.remoteWebURL {
            Divider()
            Button("Open Remote Repository", systemImage: "network") {
                NSWorkspace.shared.open(remoteURL)
            }
        }
        if let folder = store.folder {
            Divider()
            Button("Open Monitored Folder", systemImage: "folder") {
                NSWorkspace.shared.open(folder)
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if overview == .inboxes {
            RepositoryInboxesView(inboxes: inboxes, repositories: store.repositories,
                                  repositoryID: inboxes.repositoryID, isDemo: store.isDemo)
        } else if showsTraffic {
            WebsiteTrafficView(traffic: websiteTraffic, hasSelection: store.selectedRepository != nil, isDemo: store.isDemo)
        } else if let repository = store.selectedRepository {
            if repository.branch.isEmpty {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                RepositoryDetail(repository: repository, showsRepositoryChanges: $showsRepositoryChanges).id(repository.id)
            }
        } else if store.isScanning {
            ProgressView("Scanning repositories…")
                .tint(Theme.primary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            emptyState
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "externaldrive")
                .font(.system(size: 28, weight: .thin))
                .foregroundStyle(Theme.secondary)
            Text(store.folder == nil ? "Monitor your repositories" : "No repositories to show")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Theme.primary)
            Text(store.errorMessage ?? "Choose a folder containing your Git repositories.")
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center)
            Button("Choose Folder…") { store.chooseFolder() }
                .buttonStyle(RepositoryButtonStyle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Handle the custom toolbar like a title bar, retaining the window's previous size.
private struct TitleBarWindowZoom: NSViewRepresentable {
    func makeNSView(context: Context) -> ZoomView { ZoomView() }
    func updateNSView(_ view: ZoomView, context: Context) {}

    static func dismantleNSView(_ view: ZoomView, coordinator: ()) {
        view.stopMonitoring()
    }

    final class ZoomView: NSView {
        private var eventMonitor: Any?
        private var restoreFrame: NSRect?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            restoreFrame = nil
            guard window != nil else { return }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self else { return event }
                return self.handleDoubleClick(event)
            }
        }

        func stopMonitoring() {
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
            eventMonitor = nil
        }

        private func handleDoubleClick(_ event: NSEvent) -> NSEvent? {
            guard event.clickCount == 2, let window, event.window === window,
                  !window.styleMask.contains(.fullScreen), window.styleMask.contains(.resizable),
                  event.locationInWindow.y >= window.contentLayoutRect.maxY,
                  let screen = window.screen else { return event }

            // Toolbar controls and traffic-light buttons keep their normal clicks.
            if let frameView = window.contentView?.superview {
                func containsControl(_ view: NSView) -> Bool {
                    if view is TitleBarControlRegion.ControlView,
                       view.bounds.contains(view.convert(event.locationInWindow, from: nil)) {
                        return true
                    }
                    return view.subviews.contains(where: containsControl)
                }
                if containsControl(frameView) { return event }
                var hitView = frameView.hitTest(frameView.convert(event.locationInWindow, from: nil))
                while let view = hitView {
                    if view is NSControl { return event }
                    hitView = view.superview
                }
            }
            let target = screen.visibleFrame
            let current = window.frame
            let fillsScreen = abs(current.minX - target.minX) < 1
                && abs(current.minY - target.minY) < 1
                && abs(current.width - target.width) < 1
                && abs(current.height - target.height) < 1
            if fillsScreen, let restoreFrame {
                window.setFrame(window.constrainFrameRect(restoreFrame, to: screen), display: true, animate: true)
                self.restoreFrame = nil
            } else {
                restoreFrame = current
                window.setFrame(target, display: true, animate: true)
            }
            return nil
        }
    }
}

/// SwiftUI toolbar buttons share one hosting view, so mark their individual hit regions.
private struct TitleBarControlRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> ControlView { ControlView() }
    func updateNSView(_ view: ControlView, context: Context) {}

    final class ControlView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Keep the header aligned with the detail column using the native toolbar's origin.
private struct ToolbarPositionReader: NSViewRepresentable {
    let onChange: (CGFloat) -> Void

    func makeNSView(context: Context) -> PositionView {
        let view = PositionView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: PositionView, context: Context) {
        view.onChange = onChange
        view.scheduleMeasurement()
    }

    final class PositionView: NSView {
        var onChange: ((CGFloat) -> Void)?
        private var measurementPending = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            if let window {
                for name in [NSWindow.didResizeNotification, NSWindow.didEnterFullScreenNotification,
                             NSWindow.didExitFullScreenNotification] {
                    NotificationCenter.default.addObserver(self, selector: #selector(windowLayoutChanged),
                                                           name: name, object: window)
                }
            }
            scheduleMeasurement()
        }

        override func layout() {
            super.layout()
            scheduleMeasurement()
        }

        @objc private func windowLayoutChanged(_ notification: Notification) {
            scheduleMeasurement()
        }

        func scheduleMeasurement() {
            guard !measurementPending else { return }
            measurementPending = true
            // Read after AppKit lays out the toolbar, outside the SwiftUI update pass.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.measurementPending = false
                guard let window = self.window else { return }
                guard let toolbarView = window.toolbar?.items.first(where: {
                    $0.itemIdentifier.rawValue == "repository-topbar"
                })?.view, let toolbarWindow = toolbarView.window, toolbarView.bounds.width > 0 else {
                    // On fullscreen exit, AppKit may hide the wider item until it fits
                    // beside the window controls again. The content probe stays attached.
                    if !window.styleMask.contains(.fullScreen) { self.onChange?(96) }
                    return
                }
                // In fullscreen AppKit hosts the toolbar in a separate window.
                let origin = toolbarWindow.convertPoint(toScreen: toolbarView.convert(toolbarView.bounds.origin, to: nil))
                self.onChange?(max(0, origin.x - window.frame.minX))
            }
        }
    }
}

private struct SidebarBackground: View {
    var body: some View {
        Theme.sidebar
            .allowsHitTesting(false)
    }
}

private struct BranchMenuTrigger: NSViewRepresentable {
    let branch: String
    let staleBranches: [String]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator,
                              action: #selector(Coordinator.showMenu(_:)))
        button.isBordered = false
        button.isTransparent = true
        button.setAccessibilityLabel("Current branch")
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle: "Current branch: \(branch)", action: nil, keyEquivalent: "").isEnabled = false
        if !staleBranches.isEmpty {
            menu.addItem(.separator())
            menu.addItem(withTitle: "Stale branches", action: nil, keyEquivalent: "").isEnabled = false
            for title in staleBranches {
                menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
            }
        }
        button.menu = menu
        button.toolTip = "Current branch: \(branch)"
        button.setAccessibilityValue(branch)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSButton, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: proposal.height ?? 28)
    }

    final class Coordinator: NSObject {
        @objc func showMenu(_ sender: NSButton) {
            guard let window = sender.window else { return }
            // Screen coordinates increase upward, regardless of whether the button's view is flipped.
            let buttonFrame = window.convertToScreen(sender.convert(sender.bounds, to: nil))
            sender.menu?.popUp(positioning: nil, at: NSPoint(x: buttonFrame.minX, y: buttonFrame.minY - 8),
                               in: nil)
        }
    }
}

private struct ToolbarIconMenu<Content: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    let symbol: String
    let title: String
    let value: String
    var isActive = false
    @ViewBuilder let content: () -> Content
    @State private var isHovered = false

    var body: some View {
        Menu(content: content) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(!isEnabled ? Theme.disabledIcon : isHovered ? Theme.primary : isActive ? Theme.blue : Theme.secondary)
                .frame(width: 26, height: 26)
                .background(isEnabled && (isHovered || isActive) ? Theme.control : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .background { TitleBarControlRegion() }
        .onHover { isHovered = $0 }
        .help(value.isEmpty ? title : "\(title): \(value)")
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}

private struct SidebarResizeHandle: NSViewRepresentable {
    let width: CGFloat
    let maximumWidth: CGFloat
    let onResize: (CGFloat) -> Void

    func makeNSView(context: Context) -> ResizeView {
        let view = ResizeView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.splitter)
        view.setAccessibilityLabel("Resize repository sidebar")
        view.toolTip = "Drag to resize sidebar"
        return view
    }

    func updateNSView(_ view: ResizeView, context: Context) {
        view.sidebarWidth = width
        view.onResize = onResize
        view.setAccessibilityValue(width)
        view.setAccessibilityMinValue(280)
        view.setAccessibilityMaxValue(maximumWidth)
    }

    final class ResizeView: NSView {
        var sidebarWidth: CGFloat = 340
        var onResize: ((CGFloat) -> Void)?
        private var dragStart: (x: CGFloat, width: CGFloat)?

        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func mouseDown(with event: NSEvent) {
            dragStart = (event.locationInWindow.x, sidebarWidth)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let dragStart else { return }
            onResize?(dragStart.width + event.locationInWindow.x - dragStart.x)
        }

        override func mouseUp(with event: NSEvent) {
            mouseDragged(with: event)
            dragStart = nil
        }

        override func accessibilityPerformIncrement() -> Bool {
            onResize?(sidebarWidth + 20)
            return true
        }

        override func accessibilityPerformDecrement() -> Bool {
            onResize?(sidebarWidth - 20)
            return true
        }
    }
}

/// Row data changes with scans and selection, never with the scroll offset.
private struct RepositoryListRow: Equatable {
    let repository: RepositorySnapshot
    let isLoading: Bool
    let checkProgress: RepositoryCheckProgress?
    let githubCounts: GitHubRepositoryCounts?
    let inboxStatus: RepositoryInboxStore.SidebarStatus?
    let isStarred: Bool

    static func == (left: Self, right: Self) -> Bool {
        let a = left.repository
        let b = right.repository
        return a.id == b.id && a.name == b.name && a.branch == b.branch
            && a.ahead == b.ahead && a.behind == b.behind && a.changedFileCount == b.changedFileCount
            && a.staleBranches.count == b.staleBranches.count && a.worktrees.count == b.worktrees.count
            && left.hasFreshRemoteComparison == right.hasFreshRemoteComparison
            && left.isLoading == right.isLoading && left.checkProgress == right.checkProgress
            && left.githubCounts == right.githubCounts && left.inboxStatus == right.inboxStatus && left.isStarred == right.isStarred
    }

    let hasFreshRemoteComparison: Bool

    init(repository: RepositorySnapshot, isLoading: Bool, checkProgress: RepositoryCheckProgress?,
         githubCounts: GitHubRepositoryCounts?, inboxStatus: RepositoryInboxStore.SidebarStatus?, isStarred: Bool) {
        self.repository = repository
        self.isLoading = isLoading
        self.checkProgress = checkProgress
        self.githubCounts = githubCounts
        self.inboxStatus = inboxStatus
        self.isStarred = isStarred
        hasFreshRemoteComparison = repository.hasFreshRemoteComparison
    }
}

/// AppKit reuses the visible cells without hosting a SwiftUI layout tree per row.
private struct NativeRepositoryList: NSViewRepresentable {
    let rows: [RepositoryListRow]
    let selectedPath: String?
    let statusCounts: (RepositorySnapshot) -> [RepositoryIssueStatus: Int]
    let onToggleStar: (RepositorySnapshot) -> Void
    let onSelect: (RepositorySnapshot) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        let scroller = DashboardNativeScroller()
        scroller.setAccessibilityLabel("Vertical scroll bar")
        scrollView.verticalScroller = scroller
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets.bottom = 12

        let table = NSTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("repository"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.rowHeight = 52
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.setAccessibilityLabel("Repositories")
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        scrollView.documentView = table
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let table = scrollView.documentView as? NSTableView else { return }
        let coordinator = context.coordinator
        let previous = coordinator.parent
        coordinator.parent = self
        coordinator.synchronizingSelection = true
        defer { coordinator.synchronizingSelection = false }
        if table.numberOfRows != rows.count || !previous.rows.elementsEqual(rows, by: { $0.repository.id == $1.repository.id }) {
            table.reloadData()
        } else {
            let visible = table.rows(in: table.visibleRect)
            for index in visible.location..<NSMaxRange(visible) where rows.indices.contains(index) {
                if let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? RepositoryCell {
                    coordinator.configure(cell, row: index)
                }
            }
        }
        let selectedIndex = rows.firstIndex { $0.repository.id == selectedPath }
        let selection = selectedIndex.map { IndexSet(integer: $0) } ?? IndexSet()
        if table.selectedRowIndexes != selection { table.selectRowIndexes(selection, byExtendingSelection: false) }
    }

    final class RepositoryCell: NSTableCellView {
        private let rowView = RepositoryRowView()
        private let starButton = NSButton()
        private static let emptyStar = starSymbol("star")
        private static let filledStar = starSymbol("star.fill")
        var select: (() -> Void)? {
            get { rowView.select }
            set { rowView.select = newValue }
        }
        var toggleStar: (() -> Void)?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            rowView.wantsLayer = true
            rowView.layerContentsRedrawPolicy = .onSetNeedsDisplay
            rowView.autoresizingMask = [.width, .height]
            rowView.frame = bounds
            starButton.isBordered = false
            starButton.imagePosition = .imageOnly
            starButton.target = self
            starButton.action = #selector(pressStar)
            addSubview(rowView)
            addSubview(starButton)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }

        override func layout() {
            super.layout()
            let frame = NSRect(x: bounds.maxX - 60, y: bounds.midY - 14, width: 24, height: 28)
            if starButton.frame != frame { starButton.frame = frame }
        }

        fileprivate func update(_ data: RepositoryListRow, counts: [RepositoryIssueStatus: Int], isSelected: Bool) {
            let previous = rowView.presentation?.row
            let starChanged = previous?.isStarred != data.isStarred
            if starChanged {
                starButton.image = data.isStarred ? Self.filledStar : Self.emptyStar
                starButton.contentTintColor = NSColor(data.isStarred ? Theme.amber : Theme.secondary)
                starButton.toolTip = data.isStarred ? "Unstar repository" : "Star repository"
                starButton.setAccessibilityValue(data.isStarred ? "Starred" : nil)
            }
            if starChanged || previous?.repository.name != data.repository.name {
                starButton.setAccessibilityLabel(data.isStarred ? "Unstar \(data.repository.name)" : "Star \(data.repository.name)")
            }
            rowView.update(RepositoryRowView.Presentation(row: data, counts: counts, isSelected: isSelected))
        }

        @objc private func pressStar() { toggleStar?() }

        private static func starSymbol(_ name: String) -> NSImage? {
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: NativeRepositoryList
        var synchronizingSelection = false

        init(parent: NativeRepositoryList) { self.parent = parent }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.rows.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let identifier = NSUserInterfaceItemIdentifier("RepositoryCell")
            let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? RepositoryCell
                ?? RepositoryCell(frame: .zero)
            cell.identifier = identifier
            configure(cell, row: row)
            return cell
        }

        func configure(_ cell: RepositoryCell, row: Int) {
            let data = parent.rows[row]
            cell.select = { [weak self] in self?.parent.onSelect(data.repository) }
            cell.toggleStar = { [weak self] in self?.parent.onToggleStar(data.repository) }
            cell.update(data, counts: data.inboxStatus == nil ? parent.statusCounts(data.repository) : [:],
                        isSelected: data.repository.id == parent.selectedPath)
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !synchronizingSelection, let table = notification.object as? NSTableView,
                  parent.rows.indices.contains(table.selectedRow) else { return }
            parent.onSelect(parent.rows[table.selectedRow].repository)
        }
    }
}

/// AppKit owns thumb tracking and scroll offsets; drawing keeps the sidebar's
/// thin, trackless indicator without publishing offsets into SwiftUI.
final class DashboardNativeScroller: NSScroller {
    private var isHovered = false
    private var hoverTracking: NSTrackingArea?
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    // Overlay scrollers draw the track separately from the knob.
    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}

    override func drawKnob() {
        guard knobProportion < 1 else { return }
        let knob = rect(for: .knob)
        let thumb = NSRect(x: knob.midX - Theme.scrollbarWidth / 2, y: knob.minY,
                           width: Theme.scrollbarWidth, height: knob.height)
        NSColor(isHovered || hitPart == .knob ? Theme.scrollbarHover : Theme.scrollbar).setFill()
        NSBezierPath(roundedRect: thumb, xRadius: Theme.scrollbarWidth / 2,
                     yRadius: Theme.scrollbarWidth / 2).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let tracking = NSTrackingArea(rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(tracking)
        hoverTracking = tracking
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { isHovered = false; needsDisplay = true }
}

private final class RepositoryRowView: NSView {
    struct Presentation: Equatable {
        let row: RepositoryListRow
        let counts: [RepositoryIssueStatus: Int]
        let isSelected: Bool
    }

    private(set) var presentation: Presentation?
    var select: (() -> Void)?
    private var hoverTracking: NSTrackingArea?
    private var isHovered = false
    override var isFlipped: Bool { true }

    private static let nameFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let detailFont = NSFont.systemFont(ofSize: 11.5)
    private static let badgeFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    private static let countFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
    private static let branch = symbol("arrow.triangle.branch", size: 10, color: Theme.secondary)
    private static let star = symbol("star", size: 10, color: Theme.secondary)
    private static let chevron = symbol("chevron.right", size: 10, color: Theme.secondary)
    private static let badges = RepositoryIssueStatus.allCases.reduce(into: [RepositoryIssueStatus: RowSymbol]()) {
        $0[$1] = symbol($1.symbol, size: 9, color: $1.color)
    }
    private static let textColors = [Theme.primary, Theme.secondary, Theme.blue, Theme.amber].reduce(into: [Color: CGColor]()) {
        $0[$1] = NSColor($1).cgColor
    }
    private static var labelLines: [LabelKey: RowText] = [:]

    func update(_ presentation: Presentation) {
        guard self.presentation != presentation else { return }
        self.presentation = presentation
        let row = presentation.row
        let repository = row.repository
        var details = [repository.name]
        if let status = row.inboxStatus {
            details.append(status.description)
        } else {
            details.append(contentsOf: [repository.branch, "\(repository.ahead ?? 0) to push", "\(repository.behind ?? 0) to pull",
                "\(repository.changedFileCount) changed files", "\(repository.staleBranches.count) stale branches",
                "\(repository.worktrees.count) worktrees"])
            if !row.hasFreshRemoteComparison && ((repository.ahead ?? 0) > 0 || (repository.behind ?? 0) > 0) {
                details.append("Remote freshness unknown")
            }
            if let counts = row.githubCounts {
                details.append("GitHub stars: \(counts.stars.formatted()), forks: \(counts.forks.formatted())")
            }
            for status in RepositoryIssueStatus.allCases where presentation.counts[status, default: 0] > 0 {
                details.append("\(status.title): \(presentation.counts[status, default: 0])")
            }
            if row.isLoading {
                details.append(row.checkProgress.map {
                    "Scanning for issues: \($0.percentage)%, \($0.completed) of \($0.total) checks completed, \($0.remaining) remaining"
                } ?? "Scanning for issues")
            }
        }
        toolTip = details.joined(separator: " · ")
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(repository.name)
        setAccessibilityValue(details.dropFirst().joined(separator: ", "))
        setAccessibilitySelected(presentation.isSelected)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(enclosingScrollView?.documentView)
        select?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard let select else { return false }
        select()
        return true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                      owner: self, userInfo: nil)
        addTrackingArea(tracking)
        hoverTracking = tracking
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { isHovered = false; needsDisplay = true }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }


    override func updateLayer() {
        guard let presentation, let layer, bounds.width > 0, bounds.height > 0 else { return }
        let scale = window?.backingScaleFactor ?? 1
        let width = Int(ceil(bounds.width * scale))
        let height = Int(ceil(bounds.height * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: Self.colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.scaleBy(x: CGFloat(width) / bounds.width, y: CGFloat(height) / bounds.height)
        context.translateBy(x: -bounds.minX, y: bounds.maxY)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        drawContents(presentation)
        NSGraphicsContext.restoreGraphicsState()
        layer.contents = context.makeImage()
    }

    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private func drawContents(_ presentation: Presentation) {
        let row = presentation.row
        let background = bounds.insetBy(dx: 14, dy: 0)
        if presentation.isSelected || isHovered {
            NSColor(presentation.isSelected ? Theme.selection : Theme.control).setFill()
            background.fill()
        }
        if row.isLoading && row.inboxStatus == nil {
            let progress = min(1, max(0, row.checkProgress?.fraction ?? 0))
            NSColor(Theme.primary).withAlphaComponent(0.08).setFill()
            NSRect(x: background.minX, y: 0, width: max(4, background.width * progress), height: bounds.height).fill()
        }
        if !presentation.isSelected {
            NSColor(Theme.border).withAlphaComponent(0.55).setFill()
            NSRect(x: 26, y: bounds.maxY - 1, width: max(0, bounds.width - 44), height: 1).fill()
        }
        let repository = row.repository
        let hasDetail = row.inboxStatus == nil && !repository.branch.isEmpty
        let titleY = hasDetail ? bounds.midY - 8 : bounds.midY
        let titleLimit = drawBadges(presentation, right: bounds.maxX - 68, y: titleY)
        let title = Self.text(repository.name, font: Self.nameFont, color: Theme.primary, truncation: .end)
        draw(title, x: 28, y: titleY, width: titleLimit - 28)
        if hasDetail { drawDetail(row, left: 28, right: bounds.maxX - 68, y: bounds.midY + 9) }
        draw(Self.chevron, x: bounds.maxX - 25, y: bounds.midY)
    }

    private func drawBadges(_ presentation: Presentation, right: CGFloat, y: CGFloat) -> CGFloat {
        if let status = presentation.row.inboxStatus {
            let count = status.count
            let title = count.map { "\($0.formatted()) open" } ?? (status == .missing ? "No inbox" : "—")
            let label = Self.text(title, font: Self.badgeFont, color: (count ?? 0) > 0 ? Theme.blue : Theme.secondary)
            let x = right - label.width
            draw(label, x: x, y: y)
            return x - 8
        }
        var cursor = right
        for status in RepositoryIssueStatus.allCases.reversed() {
            guard let count = presentation.counts[status], count > 0 else { continue }
            let label = Self.text(count.formatted(), font: Self.badgeFont, color: status.color)
            let width = label.width + 25
            cursor -= width
            NSColor(Theme.control).setFill()
            NSBezierPath(roundedRect: NSRect(x: cursor, y: y - 10, width: width, height: 20), xRadius: 10, yRadius: 10).fill()
            draw(Self.badges[status], x: cursor + 6, y: y)
            draw(label, x: cursor + 19, y: y)
            cursor -= 4
        }
        return cursor - 4
    }

    private func drawDetail(_ row: RepositoryListRow, left: CGFloat, right: CGFloat, y: CGFloat) {
        let repository = row.repository
        let git: [(String, Int, Color, Bool)] = [
            ("↓", repository.behind ?? 0, Theme.blue, !row.hasFreshRemoteComparison),
            ("↑", repository.ahead ?? 0, Theme.blue, !row.hasFreshRemoteComparison),
            ("●", repository.changedFileCount, Theme.amber, false)
        ]
        var cursor = right
        for (symbol, count, color, provisional) in git.reversed() where count > 0 {
            let label = Self.text(count.formatted() + (provisional ? "?" : ""), font: Self.badgeFont, color: Theme.secondary)
            let marker = Self.text(symbol, font: Self.badgeFont, color: color)
            let width = label.width + marker.width + 3
            cursor -= width
            draw(marker, x: cursor, y: y)
            draw(label, x: cursor + marker.width + 3, y: y)
            cursor -= 7
        }
        var available = cursor - left
        if let counts = row.githubCounts {
            let labels = [counts.stars, counts.forks].map {
                Self.text($0.formatted(.number.notation(.compactName)), font: Self.countFont, color: Theme.secondary)
            }
            let countWidth = labels.reduce(CGFloat.zero) { $0 + $1.width + 18 }
            let branchWidth = repository.branch == "main" ? 0 : min(available, max(27, available - countWidth))
            var x = left + branchWidth
            for (image, label) in zip([Self.star, Self.branch], labels) where x + label.width + 13 <= cursor {
                draw(image, x: x, y: y)
                draw(label, x: x + 13, y: y)
                x += label.width + 18
            }
            available = branchWidth
        }
        if repository.branch != "main", available > 14 {
            draw(Self.branch, x: left, y: y)
            let name = Self.text(repository.branch, font: Self.detailFont, color: Theme.secondary, truncation: .middle)
            draw(name, x: left + 14, y: y, width: available - 18)
        }
    }

    private static func symbol(_ name: String, size: CGFloat, color: Color) -> RowSymbol? {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
                .applying(.init(hierarchicalColor: NSColor(color)))) else { return nil }
        return RowSymbol(image)
    }

    private static func text(_ string: String, font: NSFont, color: Color,
                             truncation: CTLineTruncationType? = nil) -> RowText {
        let textColor = textColors[color] ?? NSColor(color).cgColor
        if truncation != nil {
            return RowText(string, font: font, color: textColor, truncation: truncation)
        }
        let key = LabelKey(text: string, font: font, color: color)
        if let line = labelLines[key] { return line }
        let line = RowText(string, font: font, color: textColor, truncation: nil)
        // Badge values repeat across repositories. Keep the shared cache bounded.
        if labelLines.count < 256 { labelLines[key] = line }
        return line
    }

    private func draw(_ text: RowText, x: CGFloat, y: CGFloat, width: CGFloat? = nil) {
        let available = width ?? text.width
        guard available > 0, let context = NSGraphicsContext.current?.cgContext,
              let line = text.line(fitting: available) else { return }
        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: x, y: (y + text.baselineOffset).rounded())
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private func draw(_ symbol: RowSymbol?, x: CGFloat, y: CGFloat) {
        guard let symbol, let context = NSGraphicsContext.current?.cgContext,
              let bitmap = symbol.bitmap(at: window?.backingScaleFactor ?? 1) else { return }
        let size = symbol.size
        context.saveGState()
        context.translateBy(x: x, y: (y - size.height / 2).rounded() + size.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(bitmap, in: CGRect(origin: .zero, size: size))
        context.restoreGState()
    }

    /// Each label fits one line. Measure the same shaped line that gets drawn.
    private struct LabelKey: Hashable {
        let text: String
        let font: NSFont
        let color: Color
    }

    private struct RowText {
        private let line: CTLine
        private let attributes: [NSAttributedString.Key: Any]
        private let truncation: CTLineTruncationType?
        let width: CGFloat
        let baselineOffset: CGFloat

        init(_ text: String, font: NSFont, color: CGColor, truncation: CTLineTruncationType?) {
            attributes = [.font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color]
            self.truncation = truncation
            line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            width = ceil(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            baselineOffset = (ascent - descent) / 2
        }

        func line(fitting width: CGFloat) -> CTLine? {
            guard width < self.width, let truncation else { return line }
            let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
            return CTLineCreateTruncatedLine(line, width, truncation, ellipsis)
        }
    }

    /// Rasterize the small fixed symbol set once per display scale.
    private final class RowSymbol {
        private let image: NSImage
        private var rasters: [CGFloat: CGImage] = [:]
        var size: NSSize { image.size }

        init(_ image: NSImage) { self.image = image }

        func bitmap(at scale: CGFloat) -> CGImage? {
            if let raster = rasters[scale] { return raster }
            guard size.width > 0, size.height > 0 else { return nil }
            let width = Int(ceil(size.width * scale))
            let height = Int(ceil(size.height * scale))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: NSRect(origin: .zero, size: size))
            let raster = context.makeImage()
            rasters[scale] = raster
            return raster
        }
    }
}

/// Native tooltip tracking works for individual badges inside a SwiftUI button label.
struct NativeTooltip: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> TooltipView {
        let view = TooltipView()
        view.toolTip = text
        return view
    }

    func updateNSView(_ view: TooltipView, context: Context) {
        view.toolTip = text
    }

    final class TooltipView: NSView {
        // Tooltip tracking is independent of hit testing; clicks still select the row.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

private struct RepositoryDetail: View {
    let repository: RepositorySnapshot
    @Binding var showsRepositoryChanges: Bool

    var body: some View {
        RepositoryIssuesView(repository: repository, checkID: nil, showsRepositoryChanges: $showsRepositoryChanges)
            .padding(.horizontal, 24)
            .padding(.top, 24)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.background, ignoresSafeAreaEdges: [])
    }
}

enum RepositoryToolbarIcon: Shape {
    case ide
    case diff

    func path(in rect: CGRect) -> Path {
        var path = Path()
        switch self {
        case .ide:
            path.addRoundedRect(in: CGRect(x: 1, y: 2, width: 18, height: 16), cornerSize: CGSize(width: 2, height: 2))
            // Window chrome and a project sidebar make the code glyph read as an IDE.
            path.move(to: CGPoint(x: 1, y: 6))
            path.addLine(to: CGPoint(x: 19, y: 6))
            path.move(to: CGPoint(x: 6, y: 6))
            path.addLine(to: CGPoint(x: 6, y: 18))
            path.move(to: CGPoint(x: 11, y: 9))
            path.addLine(to: CGPoint(x: 9, y: 12))
            path.addLine(to: CGPoint(x: 11, y: 15))
            path.move(to: CGPoint(x: 14, y: 9))
            path.addLine(to: CGPoint(x: 16, y: 12))
            path.addLine(to: CGPoint(x: 14, y: 15))
        case .diff:
            // A folded document with explicit added and removed lines.
            path.move(to: CGPoint(x: 12, y: 1))
            for point in [CGPoint(x: 4, y: 1), CGPoint(x: 4, y: 19), CGPoint(x: 17, y: 19),
                          CGPoint(x: 17, y: 6), CGPoint(x: 12, y: 1), CGPoint(x: 12, y: 6),
                          CGPoint(x: 17, y: 6)] {
                path.addLine(to: point)
            }
            path.move(to: CGPoint(x: 6.5, y: 10))
            path.addLine(to: CGPoint(x: 10.5, y: 10))
            path.move(to: CGPoint(x: 8.5, y: 8))
            path.addLine(to: CGPoint(x: 8.5, y: 12))
            path.move(to: CGPoint(x: 12.5, y: 10))
            path.addLine(to: CGPoint(x: 14.5, y: 10))
            path.move(to: CGPoint(x: 6.5, y: 15))
            path.addLine(to: CGPoint(x: 10.5, y: 15))
            path.move(to: CGPoint(x: 12.5, y: 15))
            path.addLine(to: CGPoint(x: 14.5, y: 15))
        }
        return path.applying(CGAffineTransform(scaleX: rect.width / 20, y: rect.height / 20))
            .applying(CGAffineTransform(translationX: rect.minX, y: rect.minY))
    }
}

struct ToolbarActionButton: View {
    @Environment(\.isEnabled) private var isEnabled
    var symbol: String = ""
    var icon: RepositoryToolbarIcon? = nil
    var asset: String? = nil
    let title: String
    var isRotating = false
    var isLoading = false
    let action: () -> Void
    @State private var isHovered = false
    private var iconColor: Color { !isEnabled ? Theme.disabledIcon : isHovered ? Theme.primary : Theme.secondary }

    var body: some View {
        Button(action: action) {
            Group {
                if isLoading {
                    ProgressView().controlSize(.mini).tint(iconColor)
                } else if let asset {
                    Image(asset).renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 20, height: 20)
                } else if let icon {
                    icon.stroke(style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
                        .frame(width: 20, height: 20)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 15, weight: .regular))
                        .symbolEffect(.rotate.clockwise, isActive: isRotating)
                }
            }
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background { TitleBarControlRegion() }
        .foregroundStyle(iconColor)
        .background(isEnabled && isHovered ? Theme.control : .clear, in: RoundedRectangle(cornerRadius: 6))
        .onHover { isHovered = $0 }
        .accessibilityLabel(title)
        .help(title)
    }
}

struct RepositoryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Theme.primary)
            .padding(.horizontal, 16)
            .frame(height: 34)
            .background(configuration.isPressed ? Theme.selection : Theme.control, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.border, lineWidth: 1))
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: 9))
    }
}

struct Panel<Header: View, Content: View>: View {
    @ViewBuilder let header: Header
    @ViewBuilder let content: Content

    init(@ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content) {
        self.header = header()
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 18)
                .frame(height: 46)
            Rectangle().fill(Theme.border.opacity(0.7)).frame(height: 1)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.border, lineWidth: 1))
    }
}

/// Keeps native scrolling while using the thin, trackless indicators of the dashboard.
struct DashboardScrollView<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var position = ScrollPosition()
    // Keep a stable reference without observing it here. Scroll offsets must only
    // invalidate the indicator, not rebuild the scroll container every frame.
    @State private var scrollbar = ScrollbarState()

    var body: some View {
        ScrollView {
            content
        }
        // `.hidden` can still show native scrollers when macOS is set to Always.
        .scrollIndicators(.never)
        .scrollPosition($position)
        .onScrollGeometryChange(for: ScrollbarMetrics.self) { geometry in
            ScrollbarMetrics(
                contentHeight: geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom,
                viewportHeight: geometry.containerSize.height,
                offset: geometry.contentOffset.y + geometry.contentInsets.top,
                topInset: geometry.contentInsets.top
            )
        } action: { _, newValue in
            scrollbar.metrics = newValue
        }
        .overlay(alignment: .trailing) {
            DashboardScrollbar(state: scrollbar, position: $position)
        }
    }
}

private final class ScrollbarState: ObservableObject {
    @Published var metrics = ScrollbarMetrics()
}

private struct DashboardScrollbar: View {
    @ObservedObject var state: ScrollbarState
    @Binding var position: ScrollPosition
    @State private var dragStartOffset: CGFloat?
    @State private var isHovered = false

    private var metrics: ScrollbarMetrics { state.metrics }

    var body: some View {
        if metrics.maximumOffset > 0 {
            GeometryReader { geometry in
                let trackHeight = max(0, geometry.size.height - 8)
                let thumbHeight = min(trackHeight, max(28, trackHeight * metrics.viewportHeight / metrics.contentHeight))
                let travel = trackHeight - thumbHeight
                let thumbOffset = travel * metrics.progress

                ZStack(alignment: .top) {
                    Color.clear
                    Capsule()
                        .fill(isHovered || dragStartOffset != nil ? Theme.scrollbarHover : Theme.scrollbar)
                        .frame(width: Theme.scrollbarWidth, height: thumbHeight)
                        .offset(y: thumbOffset)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard travel > 0 else { return }
                            if dragStartOffset == nil {
                                let startY = value.startLocation.y - 4
                                let isOnThumb = startY >= thumbOffset && startY <= thumbOffset + thumbHeight
                                dragStartOffset = isOnThumb
                                    ? metrics.clampedOffset
                                    : min(metrics.maximumOffset, max(0, (startY - thumbHeight / 2) / travel * metrics.maximumOffset))
                            }
                            scroll(to: (dragStartOffset ?? 0) + value.translation.height / travel * metrics.maximumOffset)
                        }
                        .onEnded { _ in dragStartOffset = nil }
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Vertical scroll bar")
                .accessibilityValue("\(Int(metrics.progress * 100)) percent")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: scroll(to: metrics.clampedOffset + metrics.viewportHeight * 0.8)
                    case .decrement: scroll(to: metrics.clampedOffset - metrics.viewportHeight * 0.8)
                    @unknown default: break
                    }
                }
            }
            .frame(width: 12)
            .padding(.trailing, 2)
        }
    }

    private func scroll(to offset: CGFloat) {
        position.scrollTo(y: min(metrics.maximumOffset, max(0, offset)) - metrics.topInset)
    }
}

private struct ScrollbarMetrics: Equatable {
    var contentHeight: CGFloat = 0
    var viewportHeight: CGFloat = 0
    var offset: CGFloat = 0
    var topInset: CGFloat = 0

    var maximumOffset: CGFloat { max(0, contentHeight - viewportHeight) }
    var clampedOffset: CGFloat { min(maximumOffset, max(0, offset)) }
    var progress: CGFloat { maximumOffset > 0 ? clampedOffset / maximumOffset : 0 }
}

/// Plain-text editing that fits wrapped content; the surrounding panel handles scrolling.
struct MultilineTextEditor: NSViewRepresentable {
    @Binding var text: String
    let accessibilityLabel: String
    let onSubmit: () -> Void
    var submitsOnReturn = true
    var isEditable = true

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, onSubmit: onSubmit, submitsOnReturn: submitsOnReturn) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false

        let editor = NSTextView(frame: scrollView.contentView.bounds)
        editor.isRichText = false
        editor.isEditable = isEditable
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.font = .systemFont(ofSize: 12)
        editor.textColor = NSColor(Theme.primary)
        editor.insertionPointColor = NSColor(Theme.primary)
        editor.textContainerInset = NSSize(width: 4, height: 4)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.minSize = .zero
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.containerSize = NSSize(width: scrollView.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.delegate = context.coordinator
        editor.setAccessibilityLabel(accessibilityLabel)
        editor.string = text
        scrollView.documentView = editor
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onSubmit = onSubmit
        context.coordinator.submitsOnReturn = submitsOnReturn
        guard let editor = scrollView.documentView as? NSTextView else { return }
        editor.isEditable = isEditable
        if editor.string != text {
            editor.string = text
            editor.setSelectedRange(NSRange(location: 0, length: 0))
            editor.scrollRangeToVisible(NSRange(location: 0, length: 0))
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0,
              let editor = nsView.documentView as? NSTextView else { return nil }
        let font = editor.font ?? .systemFont(ofSize: 12)
        let storage = NSTextStorage(string: text, attributes: [.font: font])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(
            width: max(1, width - editor.textContainerInset.width * 2), height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = editor.textContainer?.lineFragmentPadding ?? 5
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        let contentHeight = max(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY)
        let height = ceil(max(layout.defaultLineHeight(for: font), contentHeight) + editor.textContainerInset.height * 2)
        return CGSize(width: width, height: height)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var onSubmit: () -> Void
        var submitsOnReturn: Bool
        init(text: Binding<String>, onSubmit: @escaping () -> Void, submitsOnReturn: Bool) {
            self.text = text
            self.onSubmit = onSubmit
            self.submitsOnReturn = submitsOnReturn
        }
        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard submitsOnReturn, commandSelector == #selector(NSResponder.insertNewline(_:)),
                  NSApp.currentEvent?.modifierFlags.contains(.shift) != true,
                  !textView.hasMarkedText() else { return false }
            text.wrappedValue = textView.string
            onSubmit()
            return true
        }
        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            text.wrappedValue = editor.string
        }
    }
}

/// A native popup that accepts the full width proposed by its SwiftUI container.

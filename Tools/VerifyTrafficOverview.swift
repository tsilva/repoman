import AppKit
import SwiftUI

/// Synthetic state checks and a native-window capture, without account access or saved settings changes.
@main
struct VerifyTrafficOverview: App {
    @NSApplicationDelegateAdaptor(TrafficVerifier.self) private var delegate
    @StateObject private var store = RepositoryStore()

    init() {
        precondition(CommandLine.arguments.contains("--demo") && CommandLine.arguments.contains("--traffic"))
        UserDefaults.standard.setVolatileDomain(["sidebarVisible": true, "sidebarWidth": 300.0,
            "repositoryFilter": "All", "repositorySortAscending": true,
            "AppleShowScrollBars": "Always"], forName: UserDefaults.argumentDomain)
    }

    var body: some Scene {
        WindowGroup("RepoMan traffic verification") {
            ContentView(initialTraffic: !CommandLine.arguments.contains("--repositories")).environmentObject(store)
                .frame(minWidth: 1180, minHeight: 720).preferredColorScheme(.dark)
                .onAppear {
                    store.start()
                    if let repository = store.repositories.first(where: { $0.name == "modelarchviz" }) {
                        store.select(repository)
                    }
                }
        }
        .defaultSize(width: 1586, height: 990)
        .windowStyle(.hiddenTitleBar).windowToolbarStyle(.unified)
        .restorationBehavior(.disabled)
    }
}

@MainActor
private final class TrafficVerifier: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let icon = NSImage(contentsOfFile: "image-assets/icon/icon-1024.png") {
            NSApplication.shared.applicationIconImage = icon
        }
        Task {
            do {
                try await verifyStates()
                if CommandLine.arguments.contains(where: { $0 == "--live" || $0.hasPrefix("--live=") }) { try await verifyLive() }
                try await Task.sleep(for: .seconds(1))
                guard let window = NSApp.windows.first(where: { $0.toolbar != nil }) else {
                    throw VerificationError.failed("No native window")
                }
                for (width, name) in [(1586.0, "traffic-wide.png"), (1180.0, "traffic-minimum.png")] {
                    window.setContentSize(NSSize(width: width, height: width > 1200 ? 950 : 720))
                    try await Task.sleep(for: .seconds(1))
                    if !CommandLine.arguments.contains("--repositories"), let content = window.contentView {
                        let scrollers = nativeScrollViews(in: content)
                        try check(!scrollers.contains { $0.hasHorizontalScroller }, "Horizontal scroller present")
                        try check(!scrollers.contains { scroll in
                            guard let document = scroll.documentView else { return false }
                            return document.frame.width > scroll.contentView.bounds.width + 1
                        }, "Scroll content exceeds viewport width")
                    }
                    let items = window.toolbar?.items ?? []
                    print("TOOLBAR width=\(window.frame.width) items=\(items.map { $0.itemIdentifier.rawValue }) visible=\((window.toolbar?.visibleItems ?? []).map { $0.itemIdentifier.rawValue }) frames=\(items.map { $0.view?.frame ?? .zero })")
                    guard let frame = window.contentView?.superview,
                          let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else {
                        throw VerificationError.failed("Could not capture window")
                    }
                    frame.displayIfNeeded()
                    frame.cacheDisplay(in: frame.bounds, to: bitmap)
                    guard let png = bitmap.representation(using: .png, properties: [:]) else {
                        throw VerificationError.failed("Could not encode capture")
                    }
                    if let directory = ProcessInfo.processInfo.environment["REPOMAN_SCREENSHOT_DIRECTORY"] {
                        try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
                    }
                    guard let item = items.first(where: { $0.itemIdentifier.rawValue.hasPrefix("repository-topbar") }),
                          window.toolbar?.visibleItems?.contains(where: { $0 === item }) == true else {
                        throw VerificationError.failed("Traffic toolbar is hidden at width \(width)")
                    }
                }
                print("PASS: selected-repository traffic, cache, unavailable/stale states, period switching, and native window capture")
                exit(0)
            } catch {
                fputs("Traffic verification failed: \(error)\n", stderr)
                exit(1)
            }
        }
    }

    private enum VerificationError: Error { case failed(String) }
    private func nativeScrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { nativeScrollViews(in: $0) }
    }
    private func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw VerificationError.failed(message) }
    }

    private func verifyLive() async throws {
        let start = Date()
        guard let argument = CommandLine.arguments.first(where: { $0.hasPrefix("--live=") }) else {
            throw VerificationError.failed("Use --live=owner/repository to select a reviewed GA4 binding")
        }
        let traffic = WebsiteTrafficStore(repository: String(argument.dropFirst("--live=".count)))
        await traffic.refresh(demo: false, force: true)
        print("LIVE: \(traffic.reportingSites.count)/\(traffic.visibleSites.count) configured sites returned fresh reports in \(String(format: "%.1f", Date().timeIntervalSince(start))) seconds")
        let unavailable = traffic.visibleSites.filter { traffic.report(for: $0) == nil }.map(\.hostname)
        if !unavailable.isEmpty { print("LIVE unavailable: " + unavailable.joined(separator: ", ")) }
        try check(!traffic.reportingSites.isEmpty, "No live reports available")
        if let site = traffic.reportingSites.first(where: { (traffic.report(for: $0)?.current.sessions ?? 0) > 0 }), let query = site.query {
            _ = try await Task.detached {
                (try query.breakdown(period: .month, dimension: "sessionDefaultChannelGroup"),
                 try query.breakdown(period: .month, dimension: "landingPagePlusQueryString"))
            }.value
            print("LIVE: source and landing-page reports decoded successfully")
        }
    }

    private func verifyStates() async throws {
        let scoped = WebsiteTrafficStore()
        await scoped.refresh(demo: true)
        try check(scoped.visibleSites.isEmpty && !scoped.hasReports, "Missing selection exposed traffic")
        scoped.repository = "tsilva/scummweb"
        await scoped.refresh(demo: true)
        let selectedSessions = scoped.totals.sessions
        try check(scoped.visibleSites.map(\.hostname) == ["scummweb.tsilva.eu"] && selectedSessions == 12560,
                  "Selected repository did not scope rows and totals")
        try check(scoped.previousTotals.sessions == 10064 && scoped.daily(previous: false).reduce(0, +) == selectedSessions,
                  "Selected repository did not scope comparison totals and chart")
        scoped.repository = "tsilva/modelarchviz"
        await scoped.refresh(demo: true)
        try check(scoped.visibleSites.count == 1 && scoped.totals.sessions == 5410,
                  "Changing repository did not update traffic")
        scoped.repository = "tsilva/unconfigured"
        await scoped.refresh(demo: true)
        try check(scoped.visibleSites.isEmpty && scoped.totals.sessions == 0 && !scoped.hasReports,
                  "Unconfigured repository exposed traffic")
        scoped.repository = "tsilva/scummweb"
        try check(scoped.totals.sessions == selectedSessions, "Changing selection lost cached traffic")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("repoman-traffic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let reader = directory.appendingPathComponent("reader")
        let configuration = directory.appendingPathComponent("analytics.json")
        let script = #"""
        #!/usr/bin/python3
        import json,pathlib,sys,time
        body=json.load(sys.stdin)
        directory=pathlib.Path(__file__).parent
        host=body['dimensionFilter']['andGroup']['expressions'][0]['filter']['stringFilter']['value']
        with (directory/'calls').open('a') as log:
            log.write(host+'\n')
        while (directory/'hold').exists():
            time.sleep(0.01)
        result={'metricHeaders':body['metrics'],'metadata':{'timeZone':'Europe/Lisbon'}}
        if body['dimensions'][0]['name']=='date':
            result.update(dimensionHeaders=body['dimensions'],rowCount=0)
        else:
            result.update(dimensionHeaders=body['dimensions'],rowCount=1,rows=[{'dimensionValues':[{'value':host}],'metricValues':[{'value':str(n)} for n in [42,100,220,60]]}])
        print(json.dumps(result))
        """#
        try script.write(to: reader, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: reader.path)
        let body: [String: Any] = ["reportReader": reader.path, "repositories": [
            "owner/site": ["propertyId": "123", "hostnames": ["site.example"]],
            "owner/other": ["propertyId": "456", "hostnames": ["other.example"]]
        ]]
        try JSONSerialization.data(withJSONObject: body).write(to: configuration)
        let traffic = WebsiteTrafficStore(configurationURL: configuration)
        let callLog = directory.appendingPathComponent("calls")
        func calls() -> [String] {
            ((try? String(contentsOf: callLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        await traffic.refresh(demo: false, force: true)
        try check(calls().isEmpty, "A refresh without a selection invoked the reader")
        traffic.repository = "owner/unconfigured"
        await traffic.refresh(demo: false)
        try check(calls().isEmpty, "An unconfigured selection invoked the reader")
        traffic.repository = "owner/site"
        await traffic.refresh(demo: false)
        try check(calls() == Array(repeating: "site.example", count: 3), "Refresh queried hosts outside the selection")
        try check(traffic.reportingSites.count == 1 && traffic.totals.sessions == 100, "Successful report not published")
        traffic.repository = "owner/other"
        await traffic.refresh(demo: false)
        let bothSelections = Array(repeating: "site.example", count: 3) + Array(repeating: "other.example", count: 3)
        try check(calls() == bothSelections, "Changing selection queried the wrong hosts")
        traffic.repository = "owner/site"
        await traffic.refresh(demo: false)
        try check(calls() == bothSelections, "Returning to a cached selection invoked the reader")
        try check(traffic.totals.engagement == 0.6, "Engagement numerator/denominator incorrect")
        let site = traffic.visibleSites[0]
        try check(traffic.report(for: site)?.days.count == 30, "Wrong daily window")
        try check(!traffic.isLoading(site), "Finished query retained its loading indicator")
        let hold = directory.appendingPathComponent("hold")
        try Data().write(to: hold)
        let refresh = Task { await traffic.refresh(demo: false, force: true) }
        for _ in 0..<100 {
            if traffic.isLoading(site) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let queryStarted = traffic.isLoading(site) && traffic.isRefreshing
        let retainedReport = traffic.report(for: site)?.current.sessions == 100
        traffic.period = .week
        let otherPeriodIdle = !traffic.isLoading(site)
        traffic.period = .month
        let originalPeriodLoading = traffic.isLoading(site)
        try FileManager.default.removeItem(at: hold)
        await refresh.value
        try check(queryStarted && retainedReport, "Running query did not expose loading while preserving cached traffic")
        try check(otherPeriodIdle && originalPeriodLoading, "Query loading was not scoped to its period")
        try check(!traffic.isLoading(site) && !traffic.isRefreshing, "Successful query did not clear loading")
        try "#!/bin/sh\nexit 1\n".write(to: reader, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: reader.path)
        await traffic.refresh(demo: false, force: true)
        try check(!traffic.isLoading(site) && !traffic.isRefreshing, "Failed query did not clear loading")
        try check(traffic.report(for: site)?.current.sessions == 100 && traffic.isStale(site), "Failed refresh discarded last good report")
        try check(!traffic.hasReports && traffic.totals.sessions == 0, "Stale data included in fresh totals")
        traffic.period = .week
        await traffic.refresh(demo: false, force: true)
        try check(traffic.report(for: site) == nil && !traffic.isStale(site), "Different period reused old report")
        traffic.period = .month
        try check(traffic.report(for: site)?.current.sessions == 100, "Switching period lost cached report")
        try Data("invalid".utf8).write(to: configuration)
        await traffic.refresh(demo: false, force: true)
        try check(traffic.configurationMessage != nil && traffic.visibleSites.isEmpty, "Invalid configuration left apparently valid coverage")
    }
}

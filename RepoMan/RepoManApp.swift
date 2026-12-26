import AppKit
import SwiftUI

@main
struct RepoManApp: App {
    @NSApplicationDelegateAdaptor(RepoManAppDelegate.self) private var appDelegate
    @StateObject private var store = RepositoryStore()
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.websiteTrafficRefresh) private var websiteTrafficRefresh
    @FocusedValue(\.inboxRefresh) private var inboxRefresh

    var body: some Scene {
        WindowGroup("RepoMan") {
            ContentView()
                .environmentObject(store)
                .frame(minWidth: 1_180, minHeight: 720)
                .preferredColorScheme(.dark)
                .onAppear {
                    AppUpdateController.shared.prepareToQuit = { try store.prepareForAppUpdate() }
                    AppUpdateController.shared.resumeAfterCancelledQuit = { store.isQuittingForUpdate = false }
                    AppUpdateController.shared.start()
                }
        }
        .defaultSize(width: 1_586, height: 990)
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About RepoMan") { openWindow(id: "about") }
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    openWindow(id: "about")
                    Task { await AppUpdateController.shared.check(manually: true) }
                }
            }
            CommandMenu("Repositories") {
                Button("Maintenance…") { openWindow(id: "maintenance") }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .disabled(store.isDemo)
                Button("Choose Folder…") { store.chooseFolder() }
                    .keyboardShortcut("o")
                Button(inboxRefresh != nil ? "Refresh Inboxes" : (websiteTrafficRefresh == nil ? "Refresh Overview" : "Refresh Website Traffic")) {
                    if let inboxRefresh { inboxRefresh() }
                    else if let websiteTrafficRefresh { websiteTrafficRefresh() } else { store.refreshAll() }
                }
                    .keyboardShortcut("r")
                    .disabled(inboxRefresh == nil && websiteTrafficRefresh == nil && (store.folder == nil || store.isScanning || store.isFetching))
            }
        }

        Window("Maintenance", id: "maintenance") {
            if store.isDemo {
                Text("Maintenance is unavailable in demo mode.")
            } else {
                MaintenanceView().frame(minWidth: 820, minHeight: 540).preferredColorScheme(.dark)
            }
        }
        .defaultSize(width: 980, height: 680)

        Window("About RepoMan", id: "about") {
            AboutView()
                .environmentObject(store)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Settings {
            SettingsView()
                .environmentObject(store)
                .frame(minWidth: 1_040, minHeight: 640)
        }
        .defaultSize(width: 1_340, height: 800)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
    }
}

@MainActor
private final class RepoManAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppUpdateController.acknowledgeRelaunch()
        #if DEBUG || REPOMAN_DEVELOPMENT
        NSApplication.shared.dockTile.badgeLabel = "DEV"
        #endif

        // Use the complete bundled artwork instead of a cached, system-framed icon.
        guard let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
              let icon = NSImage(contentsOf: url) else { return }
        NSApplication.shared.applicationIconImage = icon
    }
}

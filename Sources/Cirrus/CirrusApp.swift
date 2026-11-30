import AppKit
import SwiftUI

@main
struct CirrusApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = BackupStore.shared
    @State private var mounts = MountManager.shared

    var body: some Scene {
        MenuBarExtra {
            PopoverView()
                .environment(store)
                .environment(mounts)
        } label: {
            MenuBarLabel(store: store)
        }
        .menuBarExtraStyle(.window)

        Window("Backups", id: "browser") {
            BrowserView()
                .environment(store)
                .environment(mounts)
        }
        .defaultSize(width: 620, height: 600)

        Window("Kopia Settings", id: "advanced") {
            AdvancedView()
                .environment(store)
        }
        .defaultSize(width: 1100, height: 760)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var termSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--render-previews"), i + 1 < args.count {
            MainActor.assumeIsolated {
                PreviewRenderer.renderAll(to: URL(fileURLWithPath: args[i + 1]))
            }
            exit(0)
        }
        if let i = args.firstIndex(of: "--self-test") {
            let dir = i + 1 < args.count ? URL(fileURLWithPath: args[i + 1]) : nil
            Task { @MainActor in
                await SelfTest.run(trigger: args.contains("--trigger"), mount: args.contains("--mount"), renderTo: dir)
                exit(0)
            }
            return
        }
        Notifier.requestAuthorization()
        LoginItem.registerOnFirstLaunch()
        MainActor.assumeIsolated { MountManager.cleanUpLeftovers() }
        // `pkill Cirrus` (as build-app.sh --install does) sends SIGTERM, which would skip
        // applicationWillTerminate and leave backups mounted. Quit normally instead.
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { NSApp.terminate(nil) }
        term.resume()
        termSource = term
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { MountManager.shared.unmountAll() }
    }
}

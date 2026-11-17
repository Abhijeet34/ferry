import SwiftUI
import UIKit

@main
struct BGSpikeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var runner = Runner()

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                List {
                    Section("Run") {
                        LabeledContent("Status", value: runner.status)
                        LabeledContent("Received", value: ByteCountFormatter.string(fromByteCount: runner.bytes, countStyle: .file))
                        LabeledContent("Log", value: runner.logPath)
                        LabeledContent("Window", value: "\(Int(runner.seconds)) s")
                    }
                    Section("Start a mode") {
                        ForEach(Mode.allCases) { mode in
                            Button(mode.rawValue) { runner.start(mode) }
                                .disabled(runner.mode != nil)
                        }
                        Button("Stop", role: .destructive) { runner.stop() }
                            .disabled(runner.mode == nil)
                    }
                }
                .navigationTitle("Background spike")
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        MainActor.assumeIsolated { BackgroundEvents.completion = completionHandler }
    }
}

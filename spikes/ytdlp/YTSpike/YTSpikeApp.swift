import SwiftUI

@main
struct YTSpikeApp: App {
    @State private var status = "Starting"

    var body: some Scene {
        WindowGroup {
            Text(status)
                .font(.callout.monospaced())
                .padding()
                .task {
                    await Spike.run { status = $0 }
                }
        }
    }
}

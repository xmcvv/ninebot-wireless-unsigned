import SwiftUI

@main
struct ProbeApp: App {
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Text("Ninebot Probe").font(.title)
                Text("如果这个能装，问题就在原 App 的代码/配置").font(.footnote)
            }
        }
    }
}

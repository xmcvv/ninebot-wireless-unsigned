import SwiftUI

struct ContentView: View {
    var body: some View {
        VStack(spacing: 12) {
            Text("Ninebot Probe").font(.title)
            Text("空壳探针：同 plist / 同 car / 同 scene，无业务代码、无固件资源").font(.footnote).multilineTextAlignment(.center).padding()
        }
    }
}

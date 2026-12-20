import SwiftUI
import UniformTypeIdentifiers
import NinebotTFTQEMU

private let qemuLCDWidth = 854
private let qemuLCDHeight = 480

@MainActor
final class NinebotQEMUController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case starting
        case running
        case failed(String)

        var title: String {
            switch self {
            case .idle: return "未启动"
            case .starting: return "启动中"
            case .running: return "运行中"
            case .failed(let reason): return "失败：\(reason)"
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var image: CGImage?
    @Published private(set) var sourceName = ""
    private var task: Task<Void, Never>?
    private var generation = UUID()

    func start(folder: URL) {
        stop()
        let token = UUID()
        generation = token
        phase = .starting
        sourceName = folder.lastPathComponent
        task = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let xipURL = folder.appendingPathComponent("nuttx_a7_psram_xip.bin")
                let dataURL = folder.appendingPathComponent("nuttx_a7.bin")
                let xip = try Data(contentsOf: xipURL)
                let data = try Data(contentsOf: dataURL)
                guard xip.count >= 8, data.count >= 8 else {
                    throw NSError(domain: "NinebotQEMU", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "Out 镜像太短"])
                }

                let result = xip.withUnsafeBytes { xp in
                    data.withUnsafeBytes { dp in
                        tft_vm_tci.start(xp.bindMemory(to: UInt8.self).baseAddress, xip.count,
                                         dp.bindMemory(to: UInt8.self).baseAddress, data.count, false)
                    }
                }
                guard result == 0 else {
                    throw NSError(domain: "NinebotQEMU", code: Int(result),
                                  userInfo: [NSLocalizedDescriptionKey: "BES2600 QEMU 拒绝该 Out 镜像"])
                }

                await self?.setRunning(token: token)
                let bytesPerFrame = qemuLCDWidth * qemuLCDHeight * 4
                var pixels = Data(count: bytesPerFrame)
                var last: UInt64 = 0
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 30_000_000)
                    var width: Int32 = 0
                    var height: Int32 = 0
                    let next = pixels.withUnsafeMutableBytes { buffer in
                        tft_vm_tci.frame(last, buffer.bindMemory(to: UInt8.self).baseAddress,
                                         buffer.count, &width, &height)
                    }
                    guard next != 0 else { continue }
                    guard width == qemuLCDWidth, height == qemuLCDHeight else {
                        throw NSError(domain: "NinebotQEMU", code: 2,
                                      userInfo: [NSLocalizedDescriptionKey: "QEMU 输出画面尺寸异常"])
                    }
                    let provider = CGDataProvider(data: pixels as CFData)
                    let info = CGBitmapInfo.byteOrder32Little
                        .union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
                    guard let provider,
                          let frame = CGImage(width: qemuLCDWidth, height: qemuLCDHeight,
                                              bitsPerComponent: 8, bitsPerPixel: 32,
                                              bytesPerRow: qemuLCDWidth * 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: info, provider: provider,
                                              decode: nil, shouldInterpolate: true,
                                              intent: .defaultIntent) else {
                        throw NSError(domain: "NinebotQEMU", code: 3,
                                      userInfo: [NSLocalizedDescriptionKey: "QEMU 画面生成失败"])
                    }
                    last = next
                    pixels = Data(count: bytesPerFrame)
                    await self?.publish(frame, token: token)
                }
            } catch {
                await self?.fail(error.localizedDescription, token: token)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        tft_vm_tci.stop()
        image = nil
        phase = .idle
    }

    private func setRunning(token: UUID) {
        guard token == generation else { return }
        phase = .running
    }

    private func publish(_ frame: CGImage, token: UUID) {
        guard token == generation, !Task.isCancelled else { return }
        image = frame
    }

    private func fail(_ reason: String, token: UUID) {
        guard token == generation else { return }
        tft_vm_tci.stop()
        task = nil
        phase = .failed(reason)
    }

    deinit { tft_vm_tci.stop() }
}

struct NinebotQEMUView: View {
    @StateObject private var qemu = NinebotQEMUController()
    @State private var folder: URL?
    @State private var picking = false
    @State private var errorText: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            VStack(spacing: 12) {
                Group {
                    if let image = qemu.image {
                        Image(decorative: image, scale: 1)
                            .resizable().scaledToFit()
                    } else {
                        Color.black.overlay {
                            VStack(spacing: 8) {
                                ProgressView().tint(.white)
                                    .opacity(qemu.phase == .starting ? 1 : 0)
                                Text(qemu.phase.title).foregroundColor(.white)
                                Text("854 × 480").font(.caption).foregroundColor(.gray)
                            }
                        }
                    }
                }
                .aspectRatio(854.0 / 480.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))

                Text(folder.map { "来源：\($0.lastPathComponent)" } ?? "请选择已解包的 BES2600 Out 目录")
                    .font(.footnote).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack {
                    Button("选择 Out 目录") { picking = true }
                        .buttonStyle(.bordered)
                    Button(qemu.phase == .running ? "停止模拟" : "启动模拟") {
                        if qemu.phase == .running { qemu.stop() }
                        else if let folder { qemu.start(folder: folder) }
                        else { errorText = "先选择 Out 目录" }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(qemu.phase == .starting)
                }

                if let errorText {
                    Text(errorText).font(.caption).foregroundColor(.orange)
                }
                Text("仅在本机运行 BES2600 QEMU TCI，不连接车辆、不发送 BLE/Wi‑Fi 写入命令。目录必须含 nuttx_a7_psram_xip.bin 和 nuttx_a7.bin。")
                    .font(.caption2).foregroundColor(.secondary)
                Spacer()
            }
            .padding()
            .navigationTitle("TFT QEMU 模拟器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { qemu.stop(); dismiss() }
                }
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                folder = url
                errorText = nil
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    errorText = "无法打开目录：\(error.localizedDescription)"
                }
            }
        }
        .onDisappear { qemu.stop() }
    }
}

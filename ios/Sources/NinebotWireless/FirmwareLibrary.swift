import Foundation

/// 内置固件/主题库：条目来自 GitHub `ampm801031-ux/ninebot-tft-miui-firmware`（第三方公开仓库，非九号官方）。
///
/// 设计取舍：
/// - **不把 4 MB 固件打进 App**（体积 + 授权问题），改成运行时从源仓库拉一次、校验 SHA-256、落盘缓存；
/// - 缓存目录 `Documents/FirmwareCache/`，和「文件」App 里的备份目录同级，可手动清理/替换；
/// - 校验不过就报错且不覆盖旧缓存，**绝不"看着差不多就刷"**；
/// - 下载在 io 队列里同步等（4 MB），避免为一次下载引入 async 复杂度。
struct FirmwareItem: Identifiable {
    let id: String
    let title: String
    let note: String
    let url: String
    let fileName: String
    let bytes: Int
    let sha256: String
    let isTheme: Bool
}

enum FirmwareLibrary {

    static let sourceRepo = "https://github.com/ampm801031-ux/ninebot-tft-miui-firmware"
    /// 固定提交，避免 main 分支更新后出现“大小/哈希不匹配”或资源未经复核就进入刷写页。
    static let sourceCommit = "518a6785e287cf717c415a33e55f06a51ad643e9"
    static let sourceNote = "commit 518a6785（第三方公开仓库，仅供学习研究；资源清单已核对）"
    private static let rawBase = "https://raw.githubusercontent.com/ampm801031-ux/ninebot-tft-miui-firmware/\(sourceCommit)/"

    static let catalog: [FirmwareItem] = [
        FirmwareItem(id: "mios", title: "米系固件 · 新版",
                     note: "米系 UI 主题固件（A7 资源镜像已更新，含新主题素材）；D2X5+ZIP，走 16868 TFT 通道",
                     url: rawBase + "firmware/mios-tft.bin",
                     fileName: "mios-tft.bin", bytes: 4160663, sha256: "8af82440cb71cc59cf2764ccf469d9bd1ccb012b08f8f982fdf74460511be638", isTheme: false),
        FirmwareItem(id: "tft2515", title: "米系固件 · 初版 2.5.15",
                     note: "初版米系仪表固件（2026-12-13 归档）；D2X5+ZIP，走 16868 TFT 通道",
                     url: rawBase + "tft_2.5.15_firmware.bin",
                     fileName: "tft_2.5.15_firmware.bin", bytes: 4116326, sha256: "e4fe099ca788b1b90da9910602695ac3bbfdcb0723e3e00ea5c1bb0b50cc4be2", isTheme: false),
        FirmwareItem(id: "eva", title: "EVA 战术蜂窝主题",
                     note: "NTM1 主题资源包；通过受控 0x76/0x77/0x78/0x8B 链路上传，先做体检和认证",
                     url: rawBase + "themes/eva_system01.ntm",
                     fileName: "eva_system01.ntm", bytes: 440768, sha256: "c89a392140ca7c2df33880700cb79c9874de580fbd9fc6a5f2cdd6d9e16000c7", isTheme: true),
        FirmwareItem(id: "bmw_id8", title: "BMW ID8 主题",
                     note: "NTM1 主题资源包；通过受控 0x76/0x77/0x78/0x8B 链路上传，先做体检和认证",
                     url: rawBase + "themes/bmw_id8.ntm",
                     fileName: "bmw_id8.ntm", bytes: 950664, sha256: "d0bfc31a0dbbd896e9b9138dab099427e02b62e765ee2d4c56b428e2db511f1a", isTheme: true),
        FirmwareItem(id: "ktm_track_big", title: "KTM Track Big 主题",
                     note: "NTM1 主题资源包；通过受控 0x76/0x77/0x78/0x8B 链路上传，先做体检和认证",
                     url: rawBase + "themes/ktm_track_big.ntm",
                     fileName: "ktm_track_big.ntm", bytes: 482000, sha256: "de5bf4ad90fb6c656d62e5077027c0d66138dc281a2187200bc4c33e960a2e05", isTheme: true)
    ]

    static func cacheDirectory() throws -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("FirmwareCache", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func localURL(_ item: FirmwareItem) throws -> URL {
        try cacheDirectory().appendingPathComponent(item.fileName)
    }

    enum CacheState: Equatable {
        case missing
        case cached(String)          // 已缓存且 sha256 一致（返回前缀便于显示）
        case mismatch(String)        // 文件在但 sha256 不符
    }

    static func cacheState(_ item: FirmwareItem) -> CacheState {
        guard let url = try? localURL(item), FileManager.default.fileExists(atPath: url.path) else {
            return .missing
        }
        guard let d = try? Data(contentsOf: url, options: .mappedIfSafe) else { return .mismatch("读不到") }
        let h = PackageInspector.sha256(d)
        return h.lowercased() == item.sha256.lowercased()
            ? .cached(String(h.prefix(12)))
            : .mismatch(String(h.prefix(12)))
    }

    /// 下载 → 大小/哈希校验 → 原子落盘；失败只删自己的 .part，不破坏已缓存文件
    static func download(_ item: FirmwareItem, progress: (String) -> Void) throws -> URL {
        guard let u = URL(string: item.url) else {
            throw NSError(domain: "fwlib", code: 1, userInfo: [NSLocalizedDescriptionKey: "URL 非法"])
        }
        progress("下载 \(item.title)（\(item.bytes) B）…")
        var req = URLRequest(url: u)
        req.timeoutInterval = 60
        req.cachePolicy = .reloadIgnoringLocalCacheData
        var payload: Data?
        var failure: Error?
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, _, err in
            payload = data
            failure = err
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 90)
        if let failure { throw failure }
        guard let data = payload, !data.isEmpty else {
            throw NSError(domain: "fwlib", code: 2, userInfo: [NSLocalizedDescriptionKey: "下载为空"])
        }
        guard data.count == item.bytes else {
            throw NSError(domain: "fwlib", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "大小不符：期望 \(item.bytes)，实收 \(data.count)"])
        }
        let h = PackageInspector.sha256(data)
        guard h.lowercased() == item.sha256.lowercased() else {
            throw NSError(domain: "fwlib", code: 4,
                          userInfo: [NSLocalizedDescriptionKey:
                            "sha256 不符：期望 \(item.sha256.prefix(16))…，实得 \(h.prefix(16))…"])
        }
        let dst = try localURL(item)
        let tmp = dst.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: tmp)
        try data.write(to: tmp, options: .atomic)
        try? FileManager.default.removeItem(at: dst)
        try FileManager.default.moveItem(at: tmp, to: dst)
        progress("已缓存并通过 sha256 校验：\(dst.lastPathComponent)")
        return dst
    }
}

import Foundation

/// 内置固件（打进 App 包，不依赖网络）。
///
/// 全部来自本项目 2026-12 的离线核验件（MzMAX 2025 / 2PDA 基线 2.5.15）：
///   DIS  = VCU 家族 `RAW MZPROVC1`，板号 0x01，与解锁/回锁互斥同一位置；
///   TFT  = `D2X5` + ZIP@0x80，板号 0x23，写 BES 主片 4 分区（a7_xip 内含默认主题）；
///   主题 = `NTM1` 皮肤包，落背面资源片 `/data/res/skins/`，与固件物理分离。
enum FwKind: String {
    case dis, tft, theme
    var title: String {
        switch self { case .dis: return "DIS/VCU"; case .tft: return "TFT"; case .theme: return "主题" }
    }
}

struct BundledFirmware: Identifiable {
    let id: String
    let file: String              // Resources/MzMAX/<file>
    let name: String
    let kind: FwKind
    let board: UInt8?             // DIS 0x01 / TFT 0x23 / 主题 nil
    let bytes: Int
    let sha256: String
    let note: String
}

enum FirmwareBundle {

    /// 内置清单（哈希为 2026-12 离线复核值，载入前会再校验一次）
    static let items: [BundledFirmware] = [
        BundledFirmware(id: "dis_stock", file: "mzmax_dis_stock.bin", name: "DIS 原厂（回锁）",
                        kind: .dis, board: 0x01, bytes: 412736,
                        sha256: "10c06f9fb2fafeeefa9d6b5b5f2a23a571afa5b0392d961de9343c7299b835fe",
                        note: "RAW MZPROVC1 · 声明 411,704 B；MzMAX 原厂资产（= MZMIX25 stock）"),
        BundledFirmware(id: "dis_speed", file: "mzmax_dis_speed.bin", name: "DIS 解速",
                        kind: .dis, board: 0x01, bytes: 412736,
                        sha256: "c0023c8fbddc0ad9cc258203511becc8228633adf437f8a322c0b1369bc519bc",
                        note: "RAW MZPROVC1 · 25.099 km/h 显示限幅解锁；与 DIS 原厂同位置"),
        BundledFirmware(id: "dis_cand", file: "mzmax_dis_candidate.bin", name: "DIS 候选（未实车）",
                        kind: .dis, board: 0x01, bytes: 412736,
                        sha256: "1193810dc6e84fab9ebcdbff7bb91c771389c7f80ccad8a0d03e89953274480b",
                        note: "display199 autoP 候选：只绕一条限幅，不是完整解速"),
        BundledFirmware(id: "tft_stock", file: "mzmax_tft_v607_stock.bin", name: "TFT 原厂 v607",
                        kind: .tft, board: 0x23, bytes: 4019008,
                        sha256: "3b5a729d2f7977b278bd0588fa9f93934cd593255ccc00df68ff369f127c4034",
                        note: "D2X5 · tag 2.5.15 · 4 组 md5 全对；MzMAX 原厂"),
        BundledFirmware(id: "tft_egg", file: "mzmax_tft_v607_egg.bin", name: "TFT 彩蛋包 v607",
                        kind: .tft, board: 0x23, bytes: 3891272,
                        sha256: "7f2810f16761186f21523a213d3c5a3bdf3430c1408f0dd57ff5a4ada0223d93",
                        note: "D2X5 · tag 2.5.15 · 3 组 md5 全对"),
        BundledFirmware(id: "tft_mios", file: "mzmax_tft_mios.bin", name: "米系 UI 新版（含新主题）",
                        kind: .tft, board: 0x23, bytes: 4148667,
                        sha256: "f2471ddbf3ec1d0002fb4fb98cc435604a61a88194a6da3d67b40c86d693fbcc",
                        note: "第三方 2.5.15；A7 资源镜像已换（内置新主题素材）"),
        BundledFirmware(id: "tft_2515", file: "mzmax_tft_2515.bin", name: "米系 UI 初版 2.5.15",
                        kind: .tft, board: 0x23, bytes: 4116326,
                        sha256: "e4fe099ca788b1b90da9910602695ac3bbfdcb0723e3e00ea5c1bb0b50cc4be2",
                        note: "第三方 2.5.15 初版"),
        BundledFirmware(id: "theme_eva", file: "mzmax_theme_eva.ntm", name: "EVA 战术蜂窝（皮肤包）",
                        kind: .theme, board: nil, bytes: 378200,
                        sha256: "9f8514e656fe991c409927c51fdefe2426d081eb67505b90f378c0215477267a",
                        note: "NTM1 · id eva_system01；写背面资源片 /data/res/skins，需先整片备份"),
    ]

    static func url(_ item: BundledFirmware) -> URL? {
        // project.yml 用 `type: folder` 引用 Resources ⇒ Bundle 里路径是 Resources/MzMAX/…
        // 兼容三种落法（folder 引用 / group 展开 / 平铺）
        for sub in ["Resources/MzMAX", "MzMAX", nil] {
            if let u = Bundle.main.url(forResource: item.file, withExtension: nil, subdirectory: sub),
               FileManager.default.fileExists(atPath: u.path) {
                return u
            }
        }
        return nil
    }

    struct Loaded {
        let item: BundledFirmware
        let data: Data
        let sha256OK: Bool
    }

    static func load(_ item: BundledFirmware) throws -> Loaded {
        guard let u = url(item) else {
            throw NSError(domain: "bundle", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "App 包里找不到 \(item.file)（检查 Resources/MzMAX 是否打进 Bundle）"])
        }
        let d = try Data(contentsOf: u)
        let h = PackageInspector.sha256(d)
        return Loaded(item: item, data: d, sha256OK: h.lowercased() == item.sha256.lowercased())
    }
}

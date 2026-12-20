import Foundation
import CryptoKit

/// 固件包体检（只读，不写任何设备）。
///
/// 九号 TFT 的官方 OTA 包（也是本仓库 mios/tft 2.5.15 的形态）：
/// `0x00 "D2X5" | 0x04 11 22 33 44 55 66 77 88 | 0x0C ver | 0x10 LE32(ZIP 偏移，常为 0x80000000 或 0x80) | 0x14 tag | … 0x80 ZIP`
/// ZIP 内是 `nuttx_ota/ap/a7/a7_psram_xip.bin` + 各自 16 字节 `.md5`。
/// 注意 `0x10` 在样例包里写成 `00 00 00 80`（小端 = 0x80000000），真实 ZIP 起点按本文件实测为 `0x80`，
/// 所以这里不迷信该字段：以实际找 `PK\x03\x04` 的结果为准，字段值只做展示。
struct ZipEntry {
    let name: String
    let size: Int
    let method: UInt16        // 0 = stored, 8 = deflate
    let localOffset: Int
}

struct PackageInfo {
    let bytes: Int
    let sha256: String
    let md5: String
    let hasD2X5: Bool
    let versionTag: String    // "2.5.15" / "?"
    let zipOffset: Int        // -1 = 没找到 ZIP
    let entries: [ZipEntry]

    var kind: String {
        if hasD2X5 && zipOffset > 0 { return "D2X5 + ZIP（TFT OTA 包）" }
        if hasD2X5 { return "D2X5（无内嵌 ZIP）" }
        if zipOffset > 0 { return "ZIP（无 D2X5 头，可能是 DIS 包或非官方包）" }
        return "未知格式（TEA 加密包需先解密，本 App 不做解密）"
    }
    /// 只有带 D2X5 头 + ZIP 的包才允许走 16868 TFT 通道
    var isTftOta: Bool { hasD2X5 && zipOffset > 0 }
    var md5EntryCount: Int { entries.filter { $0.name.lowercased().hasSuffix(".md5") }.count }
    var imageEntryCount: Int { entries.filter { $0.name.lowercased().hasSuffix(".bin") }.count }

    var summary: String {
        var s = "格式：\(kind)\n大小：\(bytes) B ｜ 版本 tag：\(versionTag)\nsha256：\(sha256)\nmd5：\(md5)\n"
        if zipOffset > 0 {
            s += "ZIP 起点：0x\(String(zipOffset, radix: 16)) ｜ 条目 \(entries.count)（镜像 \(imageEntryCount)、md5 \(md5EntryCount)）\n"
            for e in entries {
                s += "  • \(e.name)  \(e.size) B  \(e.method == 0 ? "stored" : "deflate")\n"
            }
            if imageEntryCount > 0 && md5EntryCount == imageEntryCount {
                s += "结论：镜像与 .md5 一一对应（逐文件 md5 由设备侧 update_file 复核）\n"
            }
        }
        return s
    }
}

enum PackageInspector {

    static func sha256(_ d: Data) -> String {
        SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    static func md5(_ d: Data) -> String {
        Insecure.MD5.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    static func inspect(_ url: URL) throws -> PackageInfo {
        let d = try Data(contentsOf: url, options: .mappedIfSafe)
        return inspect(d)
    }

    static func inspect(_ d: Data) -> PackageInfo {
        let bytes = [UInt8](d)
        let hasD2X5 = bytes.count > 0x20 && bytes[0] == 0x44 && bytes[1] == 0x32 && bytes[2] == 0x58 && bytes[3] == 0x35
        var tag = "?"
        if hasD2X5 {
            let major = UInt16(bytes[0x15]), minor = UInt16(bytes[0x16]), patch = UInt16(bytes[0x17])
            tag = "\(major).\(minor).\(patch)"
        }
        let zipOffset = findZipStart(bytes)
        let entries = zipOffset > 0 ? parseCentralDirectory(bytes) : []
        return PackageInfo(bytes: bytes.count, sha256: sha256(d), md5: md5(d),
                           hasD2X5: hasD2X5, versionTag: tag, zipOffset: zipOffset, entries: entries)
    }

    /// 找 ZIP 起点（`PK\x03\x04`）；限制在前 1 MB，避免在镜像内容里误命中
    private static func findZipStart(_ b: [UInt8]) -> Int {
        let limit = min(b.count, 1024 * 1024)
        var i = 0
        while i + 4 <= limit {
            if b[i] == 0x50 && b[i + 1] == 0x4B && b[i + 2] == 0x03 && b[i + 3] == 0x04 { return i }
            i += 1
        }
        return -1
    }

    /// 从 EOCD 读中央目录，按记录解析条目名/大小/压缩方法（不支持 ZIP64，目标包都远小于 4 GB）
    private static func parseCentralDirectory(_ b: [UInt8]) -> [ZipEntry] {
        guard let eocd = findEOCD(b) else { return [] }
        guard eocd + 22 <= b.count else { return [] }
        let count = Int(readU16(b, eocd + 10))
        let cdOffset = Int(readU32(b, eocd + 16))
        guard count > 0, cdOffset > 0, cdOffset < b.count else { return [] }
        var out: [ZipEntry] = []
        var p = cdOffset
        for _ in 0..<count {
            guard p + 46 <= b.count,
                  b[p] == 0x50, b[p + 1] == 0x4B, b[p + 2] == 0x01, b[p + 3] == 0x02 else { break }
            let method = readU16(b, p + 10)
            let csize = Int(readU32(b, p + 20))
            let usize = Int(readU32(b, p + 24))
            let nameLen = Int(readU16(b, p + 28))
            let extraLen = Int(readU16(b, p + 30))
            let commentLen = Int(readU16(b, p + 32))
            let localOffset = Int(readU32(b, p + 42))
            let nameStart = p + 46
            guard nameStart + nameLen <= b.count else { break }
            let name = String(bytes: b[nameStart..<(nameStart + nameLen)], encoding: .utf8)
                ?? String(bytes: b[nameStart..<(nameStart + nameLen)], encoding: .ascii) ?? "?"
            out.append(ZipEntry(name: name, size: usize > 0 ? usize : csize, method: method, localOffset: localOffset))
            p = nameStart + nameLen + extraLen + commentLen
        }
        return out
    }

    private static func findEOCD(_ b: [UInt8]) -> Int? {
        guard b.count >= 22 else { return nil }
        let start = max(0, b.count - 66 * 1024)
        var i = b.count - 22
        while i >= start {
            if b[i] == 0x50 && b[i + 1] == 0x4B && b[i + 2] == 0x05 && b[i + 3] == 0x06 { return i }
            i -= 1
        }
        return nil
    }

    private static func readU16(_ b: [UInt8], _ o: Int) -> UInt16 {
        guard o + 2 <= b.count else { return 0 }
        return UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }

    private static func readU32(_ b: [UInt8], _ o: Int) -> UInt32 {
        guard o + 4 <= b.count else { return 0 }
        return UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }

    // MARK: 主题包 .ntm（只读体检；写入由受控 0x76/0x77/0x78/0x8B 链路负责）
    /// NTM1 布局（实测 `eva_system01.ntm`）：`0x00 "NTM1" | 0x04 flags | 0x06 LE16 ver | 0x08 LE32 size | 0x0C 16B 摘要 | 0x1C id(16B ascii) | 0x2C title(UTF-8)`
    static func describeNTM(_ url: URL) -> String {
        guard let d = try? Data(contentsOf: url, options: .mappedIfSafe) else { return "读不到文件" }
        let b = [UInt8](d)
        guard b.count > 0x2C, b[0] == 0x4E, b[1] == 0x54, b[2] == 0x4D, b[3] == 0x31 else {
            return "不是 NTM1 主题容器（大小 \(b.count) B）"
        }
        let ver = readU16(b, 0x06)
        let declared = Int(readU32(b, 0x08))
        let idBytes = Array(b[0x1C..<min(0x2C, b.count)])
        let id = idBytes.split(separator: 0).first.map { String(bytes: $0, encoding: .ascii) ?? "?" } ?? "?"
        var titleBytes: [UInt8] = []
        var p = 0x2C
        while p < b.count && p < 0x2C + 96 {
            if b[p] == 0 { break }
            titleBytes.append(b[p]); p += 1
        }
        let title = String(bytes: titleBytes, encoding: .utf8) ?? "?"
        return "主题：\(title)（id=\(id)，容器版本 \(ver)，声明大小 \(declared) B，实际 \(b.count) B）\nsha256：\(sha256(d))\n"
            + "上传前必须通过 NTM1/大小/res_id/res_ver 体检，并完成 BLE Encryption2 认证。\n"
            + "写入严格采用 0x76→0x77（128 B）→0x78→0x8B，任一步无回帧或非零状态立即中止；真实仪表写入仍需单独验证。"
    }
}

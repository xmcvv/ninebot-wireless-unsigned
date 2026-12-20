import Foundation

/// 无线备份：尝试持连 16868 并轮询 29421（不保证设备进入升级态）→ LIST /dev → 按白名单逐节点 RETR + manifest.json
///
/// 安全边界（与 Android 版同一原则）：
/// - 绝不把 /dev 全部枚举下载；只下载已证实可按块读的白名单节点（文件型 / 块设备）；
/// - /dev/ap、/dev/ap_b、ram*、data、ota_info、misc 以及所有字符设备一律不碰；
/// - 白名单之外的未知节点默认跳过并记入 manifest 的 rejected 列表，等有实机证据再加；
/// - 每个文件独立 FTP 会话，成功才落正式文件名，失败留 .part；
/// - 本备份只覆盖若干分区文件，不是 ACM 整机备份，也不代表出厂值；重复读一致只说明“内部一致”。
final class BackupService {
    struct ListResult {
        var nodes: [FtpClient.Node]
        var complete: Bool
        var error: String
    }

    struct Review {
        var allowed: [FtpClient.Node]
        var rejected: [(name: String, reason: String)]
    }

    /// 已证实可按块读的分区节点（PC 端 README/分析报告）：BES 主片与 A7 分区、ota。
    static let knownSafe = ["bes_flash", "bes_flash_sec", "a7", "a7_xyl", "a7_xip", "ota"]
    /// 已知危险/语义特殊节点：读了可能崩设备、无意义或不是镜像。
    static let knownDangerous = ["ap", "ap_b", "ram0", "ram1", "data", "ota_info", "misc", "mtd"]

    private var hold: Sock?
    private(set) var listComplete = false
    private(set) var rejectLog: [(name: String, reason: String)] = []

    func enterUpgradeState(waitSeconds: Int = 20, cancelled: () -> Bool = { false },
                           log: @escaping (String) -> Void) -> Bool {
        hold?.close(); hold = nil
        let s = Sock(host: DeviceNet.host, port: OtaClient.port)
        do {
            try s.connect(timeout: 8)
            hold = s
            log("已连 16868（控制面），等设备重挂 /data 并起 FTP …")
            let deadline = Date().addingTimeInterval(TimeInterval(waitSeconds))
            while Date() < deadline {
                if cancelled() { log("已取消等待升级态"); return false }
                if WifiJoiner.probe(host: DeviceNet.host, port: FtpClient.port, timeout: 1.2) {
                    log("FTP 29421 已就绪"); return true
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
            log("等 \(waitSeconds) 秒 FTP 仍没起来（设备可能不在升级态，或该机型根本不暴露 ftpd）")
            return false
        } catch {
            log("连 16868 失败：\(error.localizedDescription)"); return false
        }
    }

    func listDev(cancelled: () -> Bool = { false }, log: @escaping (String) -> Void) -> ListResult {
        guard let f = FtpClient.login() else {
            return ListResult(nodes: [], complete: false, error: "FTP 登录失败")
        }
        defer { f.close() }
        let r = f.list("/dev", cancelled: cancelled)
        let review = Self.review(r.nodes)
        rejectLog = review.rejected
        listComplete = r.complete
        log("LIST /dev -> \(r.nodes.count) 项，白名单可备份 \(review.allowed.count) 项，跳过 \(review.rejected.count) 项")
        for x in review.rejected { log("跳过 /dev/\(x.name)：\(x.reason)") }
        if !r.complete { log("列表不完整：\(f.lastError)") }
        return ListResult(nodes: r.nodes, complete: r.complete, error: f.lastError)
    }

    static func review(_ nodes: [FtpClient.Node]) -> Review {
        var ok: [FtpClient.Node] = []
        var bad: [(name: String, reason: String)] = []
        for n in nodes {
            switch classify(n) {
            case .safe:                ok.append(n)
            case .dangerous(let why):  bad.append((name: n.name, reason: why))
            case .unknown(let why):    bad.append((name: n.name, reason: why))
            }
        }
        return Review(allowed: ok, rejected: bad)
    }

    enum Verdict { case safe; case dangerous(String); case unknown(String) }

    static func classify(_ n: FtpClient.Node) -> Verdict {
        let name = n.name.lowercased()
        guard n.kind == "-" || n.kind == "b" else {
            return .dangerous("非文件/块设备节点（kind=\(n.kind)）")
        }
        if knownSafe.contains(name) { return .safe }
        for d in knownDangerous where name == d || name.hasPrefix(d + "_") {
            return .dangerous("已知危险/特殊节点 \(name)，读取可能崩溃或无备份意义")
        }
        if name.hasPrefix("ram") || name.hasPrefix("mtd") || name.hasPrefix("ap") {
            return .dangerous("疑似 RAM/裸 flash 节点 \(name)")
        }
        return .unknown("未列入白名单（缺少实机读取证据）")
    }

    /// 返回 manifest 路径；失败也写 manifest，但标记 complete=false，且文件名为 .part
    func download(_ nodes: [FtpClient.Node], dir: URL,
                  log: @escaping (String) -> Void,
                  progress: @escaping (String, Int, Int) -> Void,
                  cancelled: @escaping () -> Bool) -> URL? {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let picked = nodes.filter { if case .safe = Self.classify($0) { return true }; return false }
        guard !picked.isEmpty else {
            log("白名单内没有可下载节点：不生成备份，也不写“成功”manifest")
            return nil
        }
        var entries: [[String: Any]] = []
        var failures = 0
        var i = 0
        for n in picked {
            if cancelled() { break }
            i += 1
            progress("下载 \(n.name)", i, picked.count)
            let out = dir.appendingPathComponent(n.name + ".bin")
            if FileManager.default.fileExists(atPath: out.path) {
                failures += 1                                              // 已有正式文件：拒绝覆盖，保留旧备份
                log("\(n.name): FAIL(目标已存在，拒绝覆盖) \(out.path)")
                entries.append(["node": n.name, "file": n.name + ".bin.part", "ok": false,
                                "bytes": 0, "expected": n.size, "md5": "?",
                                "reason": "目标已存在，拒绝覆盖", "sec": 0])
                continue
            }
            let t0 = Date()
            let r = FtpClient.retrieve(remote: "/dev/" + n.name, to: out, expected: n.size,
                                       cancelled: cancelled)
            let sec = max(1, Int(Date().timeIntervalSince(t0)) + 1)
            let size = r.bytes
            let md5 = r.ok ? (Self.md5(of: out) ?? "?") : "?"
            if !r.ok { failures += 1 }
            let file = r.ok ? n.name + ".bin" : n.name + ".bin.part"
            log("\(n.name): \(r.ok ? "OK" : "FAIL(\(r.reason))") \(r.bytes) B"
                + (r.ok ? " md5 \(md5)" : "") + " (\(size / 1024 / Int64(sec)) KB/s)")
            entries.append(["node": n.name, "file": file, "ok": r.ok,
                            "bytes": r.bytes, "expected": n.size, "md5": md5,
                            "reason": r.reason, "sec": sec])
        }
        let allOK = failures == 0 && !cancelled() && listComplete
            && entries.count == picked.count
        let manifest: [String: Any] = [
            "device": "D2X TFT",
            "host": DeviceNet.host,
            "time": ISO8601DateFormatter().string(from: Date()),
            "scope": "仅白名单分区节点（\(Self.knownSafe.joined(separator: ","))）；非 ACM 整机备份",
            "consistency": "单次读取，仅证明本次内部一致；不代表出厂值或整机完整",
            "listComplete": listComplete,
            "complete": allOK,
            "cancelled": cancelled(),
            "failures": failures,
            "rejected": rejectLog.map { ["node": $0.name, "reason": $0.reason] },
            "files": entries
        ]
        let mf = dir.appendingPathComponent("manifest.json")
        do {
            let d = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            try d.write(to: mf, options: .atomic)
        } catch {
            log("manifest 写入失败：\(error.localizedDescription)（备份目录不完整，不报成功）")
            return nil
        }
        log(allOK ? "备份完成：\(dir.path)"
                  : "备份不完整（\(failures) 个失败\(listComplete ? "" : "，列表也不完整")，详见 manifest）：\(dir.path)")
        return mf
    }

    func leaveUpgradeState() { hold?.close(); hold = nil }

    static func md5(of url: URL) -> String? {
        guard let d = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return OtaClient.md5(d)
    }
}

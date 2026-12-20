import Foundation
import CommonCrypto

/// 16868 无线 OTA（TCP，密文不加密：明文 5A A5 帧）
///
/// 协议（3 处交叉证据：`06_刷写工具/.../nb_ota_16868.py` 实测、官方 App 反编译
/// `NinebotDebug/TftWifiOtaClient.java`、`01_分析报告/16868协议实测与逆向_20261205.md`）：
///   - 帧：`5A A5 | len | 3E(src) | 23(dst) | cmd | idx | data[len] | ck(2)`，应答 `cmd=0x0B`，**status 在 frame[6]**；
///   - BEGIN `cmd=0x07`：`legacy` = LE32(整包字节数)；`v3` = LE32 + MD5(16)。两者设备都能回 status 0，
///     但只有其中一种后面 TRANS 才会被接受（本机 D2X 实测 legacy 通，MZ 系列用 v3）→ 做成可切换；
///   - TRANS `cmd=0x08`：128 B/包，`idx` 按包号轮转；每包或每"窗口"等 1 个应答（status=5 表示请重传）；
///   - VERIFY `cmd=0x09`：legacy = `(~Σ所有字节) & 0xFFFFFFFF`（LE32）；v3 = MD5(16)；
///   - RESET `cmd=0x0A`：官方 App 在校验通过后发，仪表靠它真正进入刷写并重启（**旧版漏了这一步，传完也不会刷**）。
///
/// 实测注意：连上 TCP 后要等约 2 秒再发 BEGIN（设备要重挂 `/data`，太早会 status=9）。
final class OtaClient {
    static let defaultHost = "192.168.1.1"
    static let port = 16868
    static let pkt = 128

    enum BeginMode: String {
        case legacy = "legacy(4B 长度)"
        case v3     = "v3(长度+MD5)"
    }

    struct Result {
        var ok: Bool
        var message: String
        var packets: Int
        var errors: Int
        var seconds: Double
    }

    struct BeginInfo {
        var status: UInt8
        var window: Int          // 设备要求的窗口包数；0 = 设备没给
        var resume: Int          // 断点包号；-1 = 从头
        var raw: String
    }

    // MARK: 帧
    static func frame(cmd: UInt8, idx: UInt8, payload: Data,
                      src: UInt8 = 0x3E, dst: UInt8 = 0x23) -> Data {
        var f = Data([0x5A, 0xA5, UInt8(payload.count & 0xFF), src, dst, cmd, idx])
        f.append(payload)
        var sum = 0
        for i in 2..<f.count { sum += Int(f[i]) }
        let cs = UInt16((~sum) & 0xFFFF)
        f.append(UInt8(cs & 0xFF)); f.append(UInt8((cs >> 8) & 0xFF))
        return f
    }

    /// 读一条应答：跳过非 5A A5、校验和错的字节，只接受 cmd=0x0B
    static func readResponse(_ s: Sock, attempts: Int = 4096) throws -> [UInt8] {
        var buf: [UInt8] = []
        var guardCount = 0
        while guardCount < attempts {
            guardCount += 1
            if buf.count < 3 {
                buf.append(contentsOf: [UInt8](try s.recv(max: 256)))
                continue
            }
            if buf[0] != 0x5A || buf[1] != 0xA5 {
                buf.removeFirst()
                continue
            }
            let ln = Int(buf[2])
            let total = 9 + ln
            if buf.count < total {
                buf.append(contentsOf: [UInt8](try s.recv(max: 512)))
                continue
            }
            let f = Array(buf.prefix(total))
            var sum = 0
            for i in 2..<(7 + ln) { sum += Int(f[i]) }
            let expect = UInt16((~sum) & 0xFFFF)
            let got = UInt16(f[7 + ln]) | (UInt16(f[8 + ln]) << 8)
            if expect != got {
                buf.removeFirst()
                continue
            }
            buf.removeFirst(total)
            if f[5] == 0x0B { return f }
        }
        throw NSError(domain: "ota", code: 11,
                      userInfo: [NSLocalizedDescriptionKey: "16868 应答里没有 cmd=0x0B 的合法帧"])
    }

    static func payload(_ f: [UInt8]) -> Data {
        let ln = Int(f[2])
        guard ln > 0, f.count >= 7 + ln else { return Data() }
        return Data(f[7..<(7 + ln)])
    }

    // MARK: 发送
    /// - Parameters:
    ///   - host: 设备 AP 的 IP（由 BLE 0xEF 读到，默认 192.168.1.1）
    ///   - beginMode: BEGIN 形体；某机型只有一种能过
    ///   - window: 每多少包等一个应答；0 = 用 BEGIN 应答给出的值，没给就 1（本机实测口径）
    ///   - doVerify / doReset: 校验与"真正触发刷写"的收尾
    static func send(blob: Data, host: String = defaultHost, beginMode: BeginMode = .legacy,
                     allowedSha256: String? = nil,
                     verify: Bool = true, reset: Bool = true, window requestedWindow: Int = 0,
                     log: @escaping (String) -> Void,
                     progress: @escaping (Int, Int) -> Void,
                     cancelled: @escaping () -> Bool) -> Result {
        var res = Result(ok: false, message: "", packets: 0, errors: 0, seconds: 0)
        let inspected = PackageInspector.inspect(blob)
        guard inspected.isTftOta else {
            res.message = "拒绝：不是 D2X5 + ZIP 的 TFT OTA 包"
            return res
        }
        if let allowedSha256,
           inspected.sha256.lowercased() != allowedSha256.lowercased() {
            res.message = "拒绝：包 SHA-256 与已授权白名单不一致"
            return res
        }
        guard verify else {
            res.message = "拒绝：WiFi OTA 必须执行 VERIFY"
            return res
        }
        let t0 = Date()
        let s = Sock(host: host, port: port)
        defer { s.close() }
        do {
            try s.connect(timeout: 8)
            s.setTimeout(8)
            log("TCP \(host):\(port) 已连，等设备进升级态 2.2 s")
            Thread.sleep(forTimeInterval: 2.2)

            // 1) BEGIN
            var lenPayload = Data()
            let n = UInt32(blob.count)
            lenPayload.append(contentsOf: [UInt8(n & 0xFF), UInt8((n >> 8) & 0xFF),
                                           UInt8((n >> 16) & 0xFF), UInt8((n >> 24) & 0xFF)])
            if beginMode == .v3 { lenPayload.append(Data(md5Data(blob))) }
            try s.send(frame(cmd: 7, idx: 0, payload: lenPayload))
            let r0 = try readResponse(s)
            let st0 = r0[6]
            let beginData = payload(r0)
            var info = BeginInfo(status: st0, window: 0, resume: -1, raw: r0.map { String(format: "%02x", $0) }.joined())
            let bd = [UInt8](beginData)
            if bd.count >= 3 {
                let w = Int(bd[1]) | (Int(bd[2]) << 8)
                if w > 0 && w <= 255 { info.window = w }
            }
            if bd.count >= 7 {
                let r = Int32(bitPattern: UInt32(bd[3]) | (UInt32(bd[4]) << 8) | (UInt32(bd[5]) << 16) | (UInt32(bd[6]) << 24))
                info.resume = Int(r)
            }
            log("BEGIN[\(beginMode.rawValue)] → status \(st0)，windowing=\(info.window)，resume=\(info.resume)")
            guard st0 == 0 else {
                res.message = "BEGIN 被拒 status=\(st0)（先试另一种 BEGIN 形体；status 9 多半是没等够 2 s 或设备不在升级态）"
                res.seconds = Date().timeIntervalSince(t0)
                return res
            }

            // 2) TRANS
            let total = (blob.count + pkt - 1) / pkt
            res.packets = total
            var win = requestedWindow > 0 ? requestedWindow : (info.window > 0 ? info.window : 1)
            win = max(1, min(255, win))
            log("窗口 \(win) 包（自适应应答：窗口制设备每窗 1 个 ACK，逐包制设备每包 1 个）；共 \(total) 包")
            var i = info.resume >= 0 && info.resume < total ? info.resume + 1 : 0
            var retries = 0
            var windowed = false
            s.setTimeout(3)
            while i < total {
                if cancelled() { res.message = "已取消"; res.seconds = Date().timeIntervalSince(t0); return res }
                let end = min(total - 1, ((i / win) + 1) * win - 1)
                for idx in i...end {
                    let off = idx * pkt
                    let chunk = blob.subdata(in: off..<min(off + pkt, blob.count))
                    let indexField = UInt8((win > 1 ? idx % win : idx & 0xFF) & 0xFF)
                    try s.send(frame(cmd: 8, idx: indexField, payload: chunk))
                }
                var acks = 0
                var lastAcked = i - 1
                var failedStatus: UInt8? = nil
                var retransmitFrom: Int? = nil
                let expectAcks = end - i + 1
                s.setTimeout(3)                       // 每窗首包：等 3 s
                while acks < expectAcks {
                    if acks >= 1 { s.setTimeout(0.5) } // 后续应答：窗口制设备不会再给，短等即判
                    guard let r = try? readResponse(s) else {
                        if acks == 0 {
                            res.message = "第 \(i)–\(end) 包没有任何应答（真超时，而不是窗口差）"
                            res.seconds = Date().timeIntervalSince(t0)
                            return res
                        }
                        windowed = true
                        log("判定设备按窗口应答（本窗只回 \(acks) 个 ACK）")
                        break
                    }
                    let st = r[6]
                    let data = payload(r)
                    let ackedIndex: Int = {
                        guard data.count >= 4 else { return end }
                        let a = [UInt8](data)
                        return Int(Int32(bitPattern: UInt32(a[0]) | (UInt32(a[1]) << 8)
                                         | (UInt32(a[2]) << 16) | (UInt32(a[3]) << 24)))
                    }()
                    acks += 1
                    if st == 5 {
                        // status=5 且未带已确认包号时，从本窗开头重传；旧版回落 end 会跳过整窗
                        retransmitFrom = data.count >= 4 ? ackedIndex : i - 1
                        break
                    }
                    if st != 0 { failedStatus = st; break }
                    if ackedIndex > lastAcked && ackedIndex < total { lastAcked = ackedIndex }
                    if lastAcked >= end { break }
                    if windowed { break }
                }
                if let st = failedStatus {
                    res.errors += 1
                    res.message = "TRANS 失败 status=\(st)（包 \(end)）"
                    res.seconds = Date().timeIntervalSince(t0)
                    return res
                }
                if let from = retransmitFrom {
                    guard retries < 5 else {
                        res.message = "重传 5 次仍失败（包 \(from)）"
                        res.seconds = Date().timeIntervalSince(t0)
                        return res
                    }
                    retries += 1
                    i = (from >= -1 && from < total) ? from + 1 : i
                    log("请求重传（\(retries)/5），从包 \(i) 继续")
                    continue
                }
                retries = 0
                i = end + 1
                progress(i, total)
            }
            progress(total, total)

            // 3) VERIFY
            if verify {
                s.setTimeout(20)
                var v = Data()
                if beginMode == .v3 {
                    v.append(Data(md5Data(blob)))
                } else {
                    var sum: UInt32 = 0
                    for b in blob { sum = sum &+ UInt32(b) }
                    let inv = (~sum) & 0xFFFFFFFF
                    v.append(contentsOf: [UInt8(inv & 0xFF), UInt8((inv >> 8) & 0xFF),
                                          UInt8((inv >> 16) & 0xFF), UInt8((inv >> 24) & 0xFF)])
                }
                try s.send(frame(cmd: 9, idx: 0, payload: v))
                let rv = try readResponse(s)
                let st = rv[6]
                log("VERIFY → status \(st)")
                if st != 0 {
                    res.message = "VERIFY 失败 status=\(st)（传输不完整或包序错）"
                    res.seconds = Date().timeIntervalSince(t0)
                    return res
                }
            }

            // 4) RESET（官方流程：让仪表进入刷写并重启）
            if reset {
                try s.send(frame(cmd: 0x0A, idx: 0, payload: Data()))
                log("已发送 IAP RESET（0x0A），仪表应开始刷写并重启")
                Thread.sleep(forTimeInterval: 0.6)
            }

            res.seconds = Date().timeIntervalSince(t0)
            res.ok = res.errors == 0
            let kbps = res.seconds > 0 ? Double(blob.count) / 1024.0 / res.seconds : 0
            res.message = String(format: "%d 包 / %.1f s / %.1f KB/s / 异常 %d%@",
                                 total, res.seconds, kbps, res.errors, verify ? " / 已校验" : "")
            log("传输完成：" + res.message)
            return res
        } catch {
            res.seconds = Date().timeIntervalSince(t0)
            res.message = "失败：\(error.localizedDescription)"
            return res
        }
    }

    // MARK: MD5
    static func md5Data(_ d: Data) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        d.withUnsafeBytes { raw in
            _ = CC_MD5(raw.baseAddress, CC_LONG(d.count), &digest)
        }
        return digest
    }

    static func md5(_ d: Data) -> String {
        md5Data(d).map { String(format: "%02x", $0) }.joined()
    }
}

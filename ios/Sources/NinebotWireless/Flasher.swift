import Foundation

/// BLE 刷写：两条从官方实现（NinebotDebug `VehicleBleClient`）逐条搬过来的链路。
///
/// 1) **IAP**（板号 0x01=DIS/VCU、0x23=TFT）
///    * DIS：`0x07 BEGIN(size 4B)`；128B 分包但**按 4 KB 扇区对齐**、末包零填充到 128B；
///      每包等 ACK（status=5 → 原包重发，≤3 次）
///    * TFT：`0x07 BEGIN(size 4B + MD5 16B)`；按 BEGIN 应答里的 `responsePackCount` 分窗，
///      窗内不等 ACK、窗末等 1 个；新协议 `per==0` 时 idx 固定 0；包间 10 ms
///    * `0x09` CRC = `~Σ(bytes)`（LE32）→ `0x0A RESET`
///    * 回帧：`frame[6]` = status（0 OK / 5 重传），`frame[7..]` = data，TFT 的 data[0..4] = 已确认包号(LE32)
/// 2) **主题包**（`0x76` → `0x77`×128B → `0x78` → `0x8B`）——来自 `上位机工具/nbfw.py`，**未真机验证**
final class Flasher {

    static let chunk = 128
    static let disSector = 4096

    struct IapOptions {
        var beginWithMD5 = true       // TFT: true；DIS: false（源码就是 4 字节）
        var ackTimeout: TimeInterval = 5.0
        var resetAfter = true
        var resetSettle: TimeInterval = 1.5
        var tftPacketGap: TimeInterval = 0.010
    }

    private struct Chunk { let offset: Int; let length: Int }

    /// DIS 分包计划：按 4 KB 扇区边界切，不跨扇区（对齐 `planDisChunks`）
    private static func planDisChunks(_ total: Int) -> [Chunk] {
        var out: [Chunk] = []
        var off = 0
        while off < total {
            let remaining = total - off
            let sectorRemaining = disSector - (off % disSector)
            let len = min(chunk, min(sectorRemaining, remaining))
            out.append(Chunk(offset: off, length: len))
            off += len
        }
        return out
    }

    static func iap(data: Data, board: UInt8, ble: BleClient, options: IapOptions = IapOptions(),
                    log: @escaping (String) -> Void,
                    progress: @escaping (Int, Int) -> Void,
                    done: @escaping (Bool, String) -> Void) {

        let isTft = board == 0x23
        let steps: [Chunk] = isTft
            ? stride(from: 0, to: data.count, by: chunk).map { Chunk(offset: $0, length: min(chunk, data.count - $0)) }
            : planDisChunks(data.count)
        let total = steps.count
        guard total > 0 else { done(false, "空包"); return }
        var tftNewProtocol = false
        var tftPer = 0

        if isTft != options.beginWithMD5 {
            log("⚠️ BEGIN 形体与板号不匹配（isTft=\(isTft) beginMD5=\(options.beginWithMD5)）——以调用方为准")
        }
        log("IAP 目标板 0x\(String(format: "%02X", board))：\(data.count) B / \(total) 包（"
            + (isTft ? "128B 顺序" : "128B 按 4KB 扇区对齐，末包零填充") + "）")

        var begin = Data()
        let n = UInt32(data.count)
        begin.append(contentsOf: [UInt8(n & 0xFF), UInt8((n >> 8) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 24) & 0xFF)])
        if options.beginWithMD5 { begin.append(contentsOf: OtaClient.md5Data(data)) }
        log("0x07 BEGIN（\(options.beginWithMD5 ? "size+md5" : "legacy 4B")）…")

        ble.request(cmd: 0x07, idx: 0, data: begin, dst: board, initial: false, timeout: 8) { r in
            switch r {
            case .failure(let f):
                done(false, "BEGIN 无应答：\(f.message)")
            case .success(let rep):
                guard rep.idx == 0 else {
                    done(false, "BEGIN 被拒 status=\(rep.idx)（板号不对 / 该机型不走 BLE IAP / 包不合规）")
                    return
                }
                if isTft {
                    let a = [UInt8](rep.data)
                    let newProtocol = a.count >= 3
                    let per = newProtocol ? (Int(a[1]) | (Int(a[2]) << 8)) : 0
                    tftNewProtocol = newProtocol
                    tftPer = per
                    var resume = 0
                    if newProtocol && a.count >= 7 && (a[6] & 0x80) == 0 {
                        resume = Int(Int32(bitPattern: UInt32(a[3]) | (UInt32(a[4]) << 8)
                                           | (UInt32(a[5]) << 16) | (UInt32(a[6]) << 24)))
                    }
                    let startIdx = resume > 0 ? resume + 1 : 0
                    guard startIdx >= 0 && startIdx <= total else {
                        done(false, "断点索引非法：\(resume)/\(total)")
                        return
                    }
                    log("BEGIN 通过：\(newProtocol ? "新协议" : "旧协议")，responsePackCount=\(per)，resume=\(resume)，共 \(total) 包")
                    tftLoop(from: startIdx)
                } else {
                    log("BEGIN 通过（DIS 无分窗参数），共 \(total) 包")
                    disLoop(from: 0)
                }
            }
        }

        // MARK: TFT 循环（逐句对齐 runTftOta）
        func tftLoop(from start: Int) {
            var i = start
            var retry = 0
            let newProtocol = tftNewProtocol
            let per = tftPer

            func step() {
                if i >= total { verifyCrc(); return }
                let st = steps[i]
                var blk = data.subdata(in: st.offset..<(st.offset + st.length))
                // 零填充不是 TFT 的要求（只有 DIS 末包补零），保持原样
                if blk.isEmpty { blk = Data() }
                let needAck = !newProtocol || per == 0 || ((i + 1) % per == 0) || i == total - 1
                let idxField: UInt8 = !newProtocol ? UInt8(i & 0xFF)
                    : (per > 0 ? UInt8(i % per) : 0)

                if !needAck {
                    ble.send(cmd: 0x08, idx: idxField, data: blk, dst: board)
                    i += 1
                    if i % 256 == 0 { progress(i, total) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + options.tftPacketGap) { step() }
                    return
                }

                let minAck = (newProtocol && per > 0) ? max(0, i - per + 1) : i
                ble.request(cmd: 0x08, idx: idxField, data: blk, dst: board, initial: false, timeout: options.ackTimeout, minAckIndex: minAck) { r in
                    switch r {
                    case .failure(let f):
                        done(false, "TFT 包 \(i) 等 ACK 超时：\(f.message)")
                    case .success(let rep):
                        let status = rep.idx
                        let a = [UInt8](rep.data)
                        let acked: Int? = a.count >= 4
                            ? Int(Int32(bitPattern: UInt32(a[0]) | (UInt32(a[1]) << 8)
                                        | (UInt32(a[2]) << 16) | (UInt32(a[3]) << 24)))
                            : nil
                        if status == 5 && retry < 3 {
                            retry += 1
                            i = (acked.map { $0 >= 0 && $0 < total ? $0 + 1 : i + 1 }) ?? (i + 1)
                            log("TFT 请求重传（\(retry)/3），从包 \(i) 继续")
                            step(); return
                        }
                        guard status == 0 else {
                            done(false, "TFT IAP WRITE 失败 status=\(status) packet=\(i)")
                            return
                        }
                        retry = 0
                        i += 1
                        if i % 32 == 0 || i == total { progress(i, total) }
                        if i < total {
                            DispatchQueue.main.asyncAfter(deadline: .now() + options.tftPacketGap) { step() }
                        } else {
                            step()
                        }
                    }
                }
            }
            step()
        }

        // MARK: DIS 循环（逐句对齐 runDisOta）
        func disLoop(from start: Int) {
            var i = start
            var retry = 0

            func step() {
                if i >= total { verifyCrc(); return }
                let st = steps[i]
                var blk = data.subdata(in: st.offset..<(st.offset + st.length))
                if blk.count < chunk {   // 末包零填充到 128B（源码 Arrays.copyOf(chunk, 128)）
                    blk.append(Data(count: chunk - blk.count))
                }
                let idxField = UInt8(i & 0xFF)
                ble.request(cmd: 0x08, idx: idxField, data: blk, dst: board, initial: false, timeout: options.ackTimeout) { r in
                    switch r {
                    case .failure(let f):
                        done(false, "DIS 包 \(i) 等 ACK 超时：\(f.message)")
                    case .success(let rep):
                        let status = rep.idx
                        if status == 5 && retry < 3 {
                            retry += 1
                            log("DIS 请求重传，第 \(i) 包，重试 \(retry)/3")
                            step(); return       // 原包重发
                        }
                        guard status == 0 else {
                            done(false, "DIS IAP WRITE 失败 status=\(status) packet=\(i)")
                            return
                        }
                        retry = 0
                        i += 1
                        if i % 32 == 0 || i == total { progress(i, total) }
                        if i % 256 == 0 { log("  \(i)/\(total) 包") }
                        step()
                    }
                }
            }
            step()
        }

        func verifyCrc() {
            // 与 PC `nbfw.py iap_crc` / Android 一致：32 位累加后取反。
            // 旧版误把累加结果按 0xFFFF 截断，任何 >64KB 的镜像 CRC 都会算错。
            var sum: UInt32 = 0
            for b in data { sum = sum &+ UInt32(b) }
            let inv = ~sum
            var v = Data()
            v.append(contentsOf: [UInt8(inv & 0xFF), UInt8((inv >> 8) & 0xFF),
                                 UInt8((inv >> 16) & 0xFF), UInt8((inv >> 24) & 0xFF)])
            log(String(format: "0x09 CRC = 0x%08X", inv))
            ble.request(cmd: 0x09, idx: 0, data: v, dst: board, initial: false, timeout: 20) { r in
                switch r {
                case .failure(let f):
                    done(false, "CRC 无应答：\(f.message)")
                case .success(let rep):
                    guard rep.idx == 0 else {
                        done(false, "CRC 被拒 status=\(rep.idx)")
                        return
                    }
                    log("CRC 通过")
                    if options.resetAfter {
                        ble.send(cmd: 0x0A, idx: 0, dst: board)
                        log("已发 0x0A RESET（等待 \(options.resetSettle) s 稳定）")
                        DispatchQueue.main.asyncAfter(deadline: .now() + options.resetSettle) {
                            done(true, "\(total) 包 + CRC 通过 + RESET")
                        }
                    } else {
                        done(true, "\(total) 包 + CRC 通过")
                    }
                }
            }
        }
    }

    // MARK: 主题包
    struct ThemeOptions {
        var resType: UInt8 = 0x03
        var resID: UInt32 = 0x0000025F
        var resVer: UInt16 = 0x050F
        var crcPayload = Data([0x73, 0x33, 0x1B, 0xFB])
    }

    static func theme(data: Data, ble: BleClient, options: ThemeOptions,
                      log: @escaping (String) -> Void,
                      progress: @escaping (Int, Int) -> Void,
                      done: @escaping (Bool, String) -> Void) {
        let total = (data.count + chunk - 1) / chunk
        let n = UInt32(data.count)
        var head = Data([UInt8(n & 0xFF), UInt8((n >> 8) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 24) & 0xFF)])
        head.append(options.resType)
        head.append(contentsOf: [UInt8(options.resID & 0xFF), UInt8((options.resID >> 8) & 0xFF),
                                 UInt8((options.resID >> 16) & 0xFF), UInt8((options.resID >> 24) & 0xFF)])
        head.append(contentsOf: [UInt8(options.resVer & 0xFF), UInt8((options.resVer >> 8) & 0xFF)])
        head.append(contentsOf: OtaClient.md5Data(data))
        log("0x76 文件信息 \(head.count) B（type=0x\(String(format: "%02X", options.resType)) id=0x\(String(format: "%X", options.resID)) ver=0x\(String(format: "%X", options.resVer))）")

        ble.request(cmd: 0x76, idx: 0x01, data: head, initial: false, timeout: 8) { r in
            switch r {
            case .failure(let f):
                done(false, "0x76 无应答：\(f.message)")
            case .success(let rep):
                guard rep.idx == 0 else {
                    done(false, "0x76 被拒 status=\(rep.idx)（res_id/ver 不匹配或资源表不允许写）")
                    return
                }
                log("0x76 通过，开始传皮肤包（\(total) 包）")
                var i = 0
                func step() {
                    if i >= total { apply(); return }
                    let off = i * chunk
                    let blk = data.subdata(in: off..<min(off + chunk, data.count))
                    ble.request(cmd: 0x77, idx: UInt8(i & 0xFF), data: blk, initial: false, timeout: 5) { rr in
                        switch rr {
                        case .failure(let f): done(false, "0x77 包 \(i) 超时：\(f.message)")
                        case .success(let rp):
                            guard rp.idx == 0 else { done(false, "0x77 包 \(i) 被拒 status=\(rp.idx)"); return }
                            i += 1
                            if i % 32 == 0 || i == total { progress(i, total) }
                            step()
                        }
                    }
                }

                func apply() {
                    log("0x78 整包校验 → 0x8B 应用（该链路未真机实测）")
                    ble.request(cmd: 0x78, idx: 0x00, data: options.crcPayload, initial: false, timeout: 6) { rr in
                        switch rr {
                        case .failure(let f):
                            done(false, "0x78 校验无应答：\(f.message)（未发 0x8B，避免未经校验就应用）")
                            return
                        case .success(let rp):
                            guard rp.idx == 0 else {
                                done(false, "0x78 校验被拒 status=\(rp.idx)（CRC 载荷是未验证的固定 4 字节；未发 0x8B）")
                                return
                            }
                        }
                        var ap = Data()
                        ap.append(contentsOf: [UInt8(options.resID & 0xFF), UInt8((options.resID >> 8) & 0xFF),
                                               UInt8((options.resID >> 16) & 0xFF), UInt8((options.resID >> 24) & 0xFF)])
                        ap.append(contentsOf: [UInt8(options.resVer & 0xFF), UInt8((options.resVer >> 8) & 0xFF)])
                        ble.request(cmd: 0x8B, idx: 0x01, data: ap, initial: false, timeout: 8) { r3 in
                            switch r3 {
                            case .failure(let f): done(false, "0x8B 无应答：\(f.message)")
                            case .success(let rp):
                                guard rp.idx == 0 else { done(false, "0x8B 被拒 status=\(rp.idx)"); return }
                                done(true, "主题链路已走完（\(total) 包）——0x76/0x77/0x78/0x8B 未真机实测，是否生效需设备确认")
                            }
                        }
                    }
                }
                step()
            }
        }
    }
}

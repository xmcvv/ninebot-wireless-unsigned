import Foundation

/// BLE 刷写：两条从官方实现搬过来的链路。
///
/// 1) **IAP**（板号 0x01=DIS/VCU、0x23=TFT）——照 NinebotDebug `VehicleBleClient`：
///    * DIS：`0x07 BEGIN(size 4B)`（源码 `ByteBuffer.allocate(4)`）
///    * TFT：`0x07 BEGIN(size 4B + MD5 16B)`，并按 BEGIN 应答里的 `responsePackCount` 分窗
///    * `0x08` ×128B（窗口制只在窗末等 ACK；逐包制每包等）→ `0x09` CRC=`~Σ`(LE32) → `0x0A RESET`
///    * ACK：回帧第 6 字节 = status（0=OK，5=重传），data[0..4]=已确认包号
/// 2) **主题包**（`0x76` 27B 头 → `0x77` ×128B → `0x78` 整包校验 → `0x8B` 应用）——来自 `上位机工具/nbfw.py`
///    （依据 NinebotDashOTA 补丁），**本项目未真机验证**。
final class Flasher {

    static let chunk = 128

    // MARK: IAP
    struct IapOptions {
        var beginWithMD5 = true      // DIS 传 false（源码就是 4 字节）
        var ackTimeout: TimeInterval = 5.0
        var resetAfter = true
        var noWaitBatch = 64         // 不等 ACK 时，每 64 包让出一次主线程
    }

    static func iap(data: Data, board: UInt8, ble: BleClient, options: IapOptions = IapOptions(),
                    log: @escaping (String) -> Void,
                    progress: @escaping (Int, Int) -> Void,
                    done: @escaping (Bool, String) -> Void) {
        let total = (data.count + chunk - 1) / chunk
        guard total > 0 else { done(false, "空包"); return }
        log("IAP 目标板 0x\(String(format: "%02X", board))：\(data.count) B / \(total) 包")

        var begin = Data()
        let n = UInt32(data.count)
        begin.append(contentsOf: [UInt8(n & 0xFF), UInt8((n >> 8) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 24) & 0xFF)])
        if options.beginWithMD5 { begin.append(contentsOf: OtaClient.md5Data(data)) }
        log("0x07 BEGIN（\(options.beginWithMD5 ? "size+md5" : "legacy 4B")）…")
        ble.request(cmd: 0x07, idx: 0, data: begin, timeout: 8) { r in
            switch r {
            case .failure(let f):
                done(false, "BEGIN 无应答：\(f.message)")
            case .success(let rep):
                guard rep.idx == 0 else {
                    done(false, "BEGIN 被拒 status=\(rep.idx)（板号不对 / 该机型不走 BLE IAP / 包不合规）")
                    return
                }
                let a = [UInt8](rep.data)
                let per = a.count >= 3 ? (Int(a[1]) | (Int(a[2]) << 8)) : 0
                var resume = 0
                if a.count >= 7 {
                    resume = Int(Int32(bitPattern: UInt32(a[3]) | (UInt32(a[4]) << 8)
                                       | (UInt32(a[5]) << 16) | (UInt32(a[6]) << 24)))
                }
                log("BEGIN 通过：\(per == 0 ? "逐包 ACK" : "每 \(per) 包一个 ACK")，断点 \(resume)，共 \(total) 包")
                write(from: resume > 0 ? min(resume + 1, total) : 0, per: per)
            }
        }

        func write(from start: Int, per: Int) {
            var i = start
            var retry = 0

            func step() {
                if i >= total { verifyCrc(); return }
                let off = i * chunk
                let blk = data.subdata(in: off..<min(off + chunk, data.count))
                let idxField = UInt8((per > 0 ? (i % per) : (i & 0xFF)) & 0xFF)
                let needAck = per == 0 || ((i + 1) % per == 0) || i == total - 1

                if !needAck {
                    ble.send(cmd: 0x08, idx: idxField, data: blk)
                    i += 1
                    if i % options.noWaitBatch == 0 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { step() }
                    } else {
                        step()
                    }
                    return
                }

                ble.request(cmd: 0x08, idx: idxField, data: blk, timeout: options.ackTimeout) { r in
                    switch r {
                    case .failure(let f):
                        done(false, "包 \(i) 等 ACK 超时：\(f.message)（若是窗口制，说明 BEGIN 给的 per 不对）")
                    case .success(let rep):
                        let st = rep.idx
                        let a = [UInt8](rep.data)
                        let acked: Int? = a.count >= 4
                            ? Int(Int32(bitPattern: UInt32(a[0]) | (UInt32(a[1]) << 8)
                                        | (UInt32(a[2]) << 16) | (UInt32(a[3]) << 24)))
                            : nil
                        if st == 5 && retry < 3 {
                            retry += 1
                            i = (acked.map { $0 >= 0 && $0 < total ? $0 + 1 : i + 1 }) ?? (i + 1)
                            log("设备要求重传（\(retry)/3），从包 \(i) 继续")
                            step(); return
                        }
                        guard st == 0 else {
                            done(false, "包 \(i) 被拒 status=\(st)")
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
            var sum: UInt32 = 0
            for b in data { sum = sum &+ UInt32(b) }
            let inv = (~sum) & 0xFFFFFFFF
            var v = Data()
            v.append(contentsOf: [UInt8(inv & 0xFF), UInt8((inv >> 8) & 0xFF),
                                 UInt8((inv >> 16) & 0xFF), UInt8((inv >> 24) & 0xFF)])
            log(String(format: "0x09 CRC = 0x%08X", inv))
            ble.request(cmd: 0x09, idx: 0, data: v, timeout: 20) { r in
                switch r {
                case .failure(let f):
                    done(false, "CRC 无应答：\(f.message)")
                case .success(let rep):
                    guard rep.idx == 0 else {
                        done(false, "CRC 被拒 status=\(rep.idx)（传输不完整或包序错）")
                        return
                    }
                    log("CRC 通过")
                    if options.resetAfter {
                        ble.send(cmd: 0x0A, idx: 0)
                        log("已发 0x0A RESET（设备进刷写并重启；ACM 复位会切 BES 电源，仪表可能黑一下）")
                    }
                    done(true, "\(total) 包 + CRC 通过" + (options.resetAfter ? " + RESET" : ""))
                }
            }
        }
    }

    // MARK: 主题包
    struct ThemeOptions {
        var resType: UInt8 = 0x03
        var resID: UInt32 = 0x0000025F
        var resVer: UInt16 = 0x050F
        /// 0x78 的整包校验值：项目工具里是固定 4 字节，**未验证**，可在界面上改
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

        ble.request(cmd: 0x76, idx: 0x01, data: head, timeout: 8) { r in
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
                    ble.request(cmd: 0x77, idx: UInt8(i & 0xFF), data: blk, timeout: 5) { rr in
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
                    log("0x78 整包校验 → 0x8B 应用")
                    ble.request(cmd: 0x78, idx: 0x00, data: options.crcPayload, timeout: 6) { rr in
                        if case .failure(let f) = rr { log("0x78 无应答（继续尝试 0x8B）：\(f.message)") }
                        var ap = Data()
                        ap.append(contentsOf: [UInt8(options.resID & 0xFF), UInt8((options.resID >> 8) & 0xFF),
                                               UInt8((options.resID >> 16) & 0xFF), UInt8((options.resID >> 24) & 0xFF)])
                        ap.append(contentsOf: [UInt8(options.resVer & 0xFF), UInt8((options.resVer >> 8) & 0xFF)])
                        ble.request(cmd: 0x8B, idx: 0x01, data: ap, timeout: 8) { r3 in
                            switch r3 {
                            case .failure(let f): done(false, "0x8B 无应答：\(f.message)")
                            case .success(let rp):
                                guard rp.idx == 0 else { done(false, "0x8B 被拒 status=\(rp.idx)"); return }
                                done(true, "主题包上传完成（\(total) 包），仪表应重启刷新资源")
                            }
                        }
                    }
                }
                step()
            }
        }
    }
}

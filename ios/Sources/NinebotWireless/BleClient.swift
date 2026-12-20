import Foundation
import CoreBluetooth

/// 九号仪表 BLE（NUS 通道 + 短帧）
///
/// 帧（请求与应答同构，实测自仪表侧日志与官方 App 反编译）：
///   `5A A5 | len | 3E(src) | 23(dst) | cmd | idx | data[len] | ck_lo ck_hi`
///   `ck = ~Σ(frame[2...6+len]) & 0xFFFF`（小端；即从 len 字节起算到 data 末字节）
///   - 读请求 `cmd=0x01 idx <1 字节长度>`；应答 `cmd=0x04`，应答第 6 字节是**被读的 idx**，data 从第 7 字节起。
///   - 写请求 `cmd=0x02`（要 ACK）/`0x03`（不要）；ACK 是 `cmd=0x05`。
///   - 身份读取 `cmd=0x5B idx=0`：应答 `idx` 字节 = 是否已存密码，data[0..16]=authParam，data[16..30]=SN。
///
/// 本机实测约束（来自 `上位机工具/BLE通道实测结论.md`、`蓝牙接收记录.py`）：
///   - 明文会话可用（0x5B 成功、寄存器读写可用）；仪表**一旦被别的 App 认证过**，同一上电周期只收加密帧，
///     此时任何明文帧都会静默零回帧 → 不是通道坏，重启仪表即可恢复明文口径。
///   - 四个特征组合里只有「Nordic 写 6E400002 + Nordic 通知 6E400003」能收到回帧（004/006 零回帧）。
///   - 一次通知里可能粘两条帧；MTU 小的时候一条 16 字节应答（25 字节帧）还会被拆到两条通知。
///     ⇒ 必须做接收缓冲 + 按 len 切帧 + 校验和验证，不能假设"一次回调=一整帧"。
///   - iOS 的 `writeValue(type:.withoutResponse)` 在外设缓冲已满时会**静默丢弃**，
///     必须用 `canSendWriteWithoutResponse` / `peripheralIsReady` 做流控，否则连续三条读会丢两条。
///
/// 就绪判据：写特征存在 + **6E400003 订阅成功**（其它通知特征订阅成功不算就绪，只记警告）。
final class BleClient: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {

    // MARK: 常量
    static let wrUUID   = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let ntfUUID  = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    static let altNotiA = CBUUID(string: "6E400004-0000-0000-006E-696E65626F74")
    static let altNotiB = CBUUID(string: "6E400006-0000-0000-006E-696E65626F74")

    /// 读热点用的寄存器与长度（长度必须与官方 App 一致：SSID 16 B、口令 8 B、IP 4 B）
    static let regSSID: UInt8 = 0xE3
    static let regPass: UInt8 = 0xEB
    static let regIP: UInt8   = 0xEF
    static let lenSSID: UInt8 = 0x10
    static let lenPass: UInt8 = 0x08
    static let lenIP: UInt8   = 0x04

    // MARK: 对外类型
    struct Dev: Identifiable {
        let id: String
        let name: String
        let rssi: Int
    }

    struct Identity {
        let serial: String        // 14 字符
        let savedKey: Bool        // 仪表已存过 BLE 密码
        let authParamLen: Int
        var modelCode: String { serial.count >= 4 ? String(serial.prefix(4)) : "?" }
        var modelName: String { BleClient.modelName(forSerial: serial) }
    }

    struct Failure: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    /// 车型表：与 NinebotDebug `VehicleModelCatalog.java` 对齐（前四位代号）
    static let modelCatalog: [String: String] = [
        "2PDE": "MzMIX 2025", "2PDA": "MzMAX 2025 / MMAX2 110P", "0WDA": "MzMIX 2024",
        "2PDD": "Mz110", "2VDA": "MMAX110 Mk2", "1RDA": "MMAX2 110P", "1RDF": "MMAX2 110P EVA",
        "N4DE": "Dz110P", "N4DI": "Dz110P Mk2", "1PDB": "Kz110", "0KDK": "F2z110 MAX",
        "0MDA": "Cz90", "26DA": "Fz1 60", "36DC": "FZ330", "36DB": "Fz3 110",
        "3QDB": "Fz5 110", "4LDA": "Mz3 30", "4LDB": "Mz3 30闪骑", "2HDC": "N3 70c"
    ]
    static func modelName(forSerial sn: String) -> String {
        let key = String(sn.uppercased().prefix(4))
        return modelCatalog[key] ?? "未知代号 \(key)"
    }

    // MARK: 回调
    var onLog: ((String) -> Void)?
    var onDevices: (([Dev]) -> Void)?
    var onConnected: ((String) -> Void)?
    var onDisconnected: ((String) -> Void)?
    var onIncompatible: ((String) -> Void)?
    var onReply: ((UInt8, UInt8, Data) -> Void)?
    var onState: ((String) -> Void)?
    var onIdentity: ((Identity) -> Void)?
    /// 临时配对过程状态（如"请在车辆按键上确认配对"）
    var onPairStatus: ((String) -> Void)?

    // MARK: 内部状态
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var wr: CBCharacteristic?
    /// 真正收到帧的通知通道（只认 Nordic 6E400003；其它通道为"订阅成功但实测零回帧"）
    private var notifyChannel: CBUUID?
    private var notifyReady = false
    private var writesNeedResponse = false
    private var awaitingWriteResponse = false
    private var txQueue: [Data] = []
    private var rxBuffer = Data()

    private var found: [Dev] = []
    private var peripherals: [String: CBPeripheral] = [:]
    private var scanTimer: Timer?
    private(set) var scanning = false
    private var scanToken = 0

    private var pendingConnect: CBPeripheral?
    /// 一条应答帧（第 6 字节是 idx：读应答里是被读寄存器，0x5B 里是 savedKey 标志）
    struct Reply {
        let idx: UInt8
        let data: Data
    }
    private var pending: Pending?
    private struct Pending {
        let match: (UInt8, UInt8, Data) -> Bool
        let initial: Bool
        let done: (Result<Reply, Failure>) -> Void
        let work: DispatchWorkItem
    }

    // MARK: Encryption2 状态（对齐 VehicleBleClient）
    private var crypto: NinebotCrypto?
    private var useInitialFrame = true     // true=初始帧（仅 0x5B）；false=会话帧
    private var txCounter = 2
    private var highestReceived = -1
    private var serialBytes = Data()
    private var authParam = Data()
    private var ignoreMacMismatch = false
    private(set) var authenticated = false

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)   // 主队列
    }

    var stateDescription: String {
        switch central.state {
        case .poweredOn:    return "蓝牙：可用"
        case .poweredOff:   return "蓝牙：已关闭（请在设置中打开）"
        case .unauthorized: return "蓝牙：未授权（请到 设置→本 App 允许蓝牙）"
        case .unsupported:  return "本机不支持 BLE"
        case .resetting:    return "蓝牙：正在重置，请稍候"
        case .unknown:      return "蓝牙：状态未知，稍候"
        @unknown default:   return "蓝牙：未知状态"
        }
    }

    var isReady: Bool { peripheral?.state == .connected && wr != nil && notifyReady }

    // MARK: 扫描
    func scan(seconds: Double = 10) {
        scanToken += 1
        let token = scanToken
        guard central.state == .poweredOn else {
            let why = stateDescription
            log(why); onState?(why); onDevices?([])
            return
        }
        stopScan(notify: false)
        found.removeAll(); peripherals.removeAll()
        scanning = true
        onDevices?([])
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        log("扫描 \(Int(seconds)) 秒（不按名称过滤；九号仪表广播名通常就是 SN）")
        scanTimer?.invalidate()
        scanTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            guard let self else { return }
            guard self.scanToken == token else { return }     // 旧一轮的定时器
            self.finishScan()
        }
    }

    func stopScan(notify: Bool = true) {
        scanTimer?.invalidate(); scanTimer = nil
        if central.state == .poweredOn { central.stopScan() }
        scanning = false
        if notify { onDevices?(found) }
    }

    private func finishScan() {
        central.stopScan()
        scanning = false
        scanTimer = nil
        onDevices?(found)
        log("扫描结束：\(found.count) 台")
    }

    // MARK: 连接
    func connect(_ dev: Dev) {
        guard let p = peripherals[dev.id] else { log("连不上（请重新扫描）"); return }
        connect(peripheral: p)
    }

    func connect(peripheral p: CBPeripheral) {
        guard central.state == .poweredOn else {
            log("蓝牙不可用：\(stateDescription)"); onIncompatible?(stateDescription); return
        }
        stopScan()
        if let cur = peripheral {
            if cur === p {
                if isReady { onConnected?(p.name ?? "(未命名)") } else if cur.state == .connected {
                    log("已连上，等待服务发现/订阅…")
                }
                return
            }
            // 先断开旧连接，等 didDisconnect 再连新的——同一时刻 cancel+connect 会竞态
            pendingConnect = p
            log("先释放旧连接…")
            central.cancelPeripheralConnection(cur)
            return
        }
        startConnect(p)
    }

    private func startConnect(_ p: CBPeripheral) {
        peripheral = p
        wr = nil; notifyReady = false; notifyChannel = nil
        writesNeedResponse = false; awaitingWriteResponse = false
        txQueue.removeAll(); rxBuffer = Data()
        failPending(BleClient.Failure(message: "连接被重新建立"))
        p.delegate = self
        log("连接 \(p.name ?? "(未命名)") …")
        central.connect(p, options: nil)
    }

    func disconnect() {
        pendingConnect = nil
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral = nil; wr = nil; notifyReady = false; notifyChannel = nil
        txQueue.removeAll()
        failPending(BleClient.Failure(message: "已主动断开"))
    }

    // MARK: 帧构造
    static func plainFrame(cmd: UInt8, idx: UInt8, data: Data = Data(),
                           src: UInt8 = 0x3E, dst: UInt8 = 0x23) -> Data {
        var f = Data([0x5A, 0xA5, UInt8(data.count & 0xFF), src, dst, cmd, idx])
        f.append(data)
        return f
    }

    /// 明文帧 → 线上字节（Encryption2：初始帧 or 会话帧）
    private func toWire(_ plain: Data, initial: Bool) -> Data {
        guard let c = crypto else { return plain }
        let p = [UInt8](plain)
        if initial { return Data(c.encryptInitial(p)) }
        let ctr = nextCounter()
        return Data(c.encryptFrame(counter: ctr, plain: p))
    }

    private func nextCounter() -> Int {
        let v = txCounter
        txCounter += 1
        return v
    }

    /// 发送一条帧；写入走队列 + 流控（iOS withoutResponse 满缓冲会静默丢帧）
    func send(cmd: UInt8, idx: UInt8, data: Data = Data(), dst: UInt8 = 0x23) {
        guard isReady else { log("未就绪（写特征或通知订阅未完成），未发送"); return }
        let plain = Self.plainFrame(cmd: cmd, idx: idx, data: data, dst: dst)
        enqueue(toWire(plain, initial: useInitialFrame))
    }

    // MARK: 请求应答（一次只挂一条，和设备的串行应答一致）
    /// 读寄存器：`cmd=0x01 idx len`，等 `cmd=0x04 idx` 的应答
    func readRegister(idx: UInt8, len: UInt8, timeout: TimeInterval = 3.5,
                      completion: @escaping (Result<Data, Failure>) -> Void) {
        guard isReady else {
            completion(.failure(BleClient.Failure(message: "未就绪：写特征或 6E400003 订阅未完成")))
            return
        }
        guard authenticated else {
            completion(.failure(BleClient.Failure(message: "未完成 Encryption2 认证：先读 0x5B，再用 16 位 BLE 密码认证")))
            return
        }
        if pending != nil {
            completion(.failure(BleClient.Failure(message: "上一条请求还没结束")))
            return
        }
        arm(match: { cmd, replyIdx, _ in cmd == 0x04 && replyIdx == idx },
            timeout: timeout, tag: String(format: "读 idx=0x%02X len=%d", idx, len),
            completion: { r in
                switch r {
                case .failure(let f): completion(.failure(f))
                case .success(let reply): completion(.success(reply.data))
                }
            })
        let plain = Self.plainFrame(cmd: 0x01, idx: idx, data: Data([len]), dst: 0x23)
        enqueue(toWire(plain, initial: false))
    }

    /// 通用请求：发一条帧，等"回帧 cmd == 发出去的 cmd"（IAP 与皮肤通道都这样回；
    /// 回帧第 6 字节 = status，IAP 的 data[0..4] 是已确认包号）
    func request(cmd: UInt8, idx: UInt8, data: Data = Data(), dst: UInt8 = 0x23,
                 initial: Bool? = nil, timeout: TimeInterval = 4,
                 minAckIndex: Int? = nil,
                 requireIdx: UInt8? = nil,
                 completion: @escaping (Result<Reply, Failure>) -> Void) {
        guard isReady else {
            completion(.failure(BleClient.Failure(message: "未就绪：写特征或 6E400003 订阅未完成")))
            return
        }
        guard pending == nil else {
            completion(.failure(BleClient.Failure(message: "上一条请求还没结束")))
            return
        }
        // 对齐 Java `isMatchingIapAck`：status!=0 或 data 不足 4 字节时一律接受；
        // 否则要求 data[0..4](LE) >= minAckIndex，避免吃掉上一窗残留的旧 ACK
        let initNow = initial ?? useInitialFrame
        arm(match: { replyCmd, replyIdx, d in
            guard replyCmd == cmd else { return false }
            if let want = requireIdx, replyIdx != want { return false }
            guard let minIdx = minAckIndex, replyIdx == 0, d.count >= 4 else { return true }
            let a = [UInt8](d)
            let acked = Int(Int32(bitPattern: UInt32(a[0]) | (UInt32(a[1]) << 8)
                                  | (UInt32(a[2]) << 16) | (UInt32(a[3]) << 24)))
            return acked >= minIdx
        },
            timeout: timeout, tag: String(format: "cmd=0x%02X idx=0x%02X", cmd, idx),
            initial: initNow, completion: completion)
        let plain = Self.plainFrame(cmd: cmd, idx: idx, data: data, dst: dst)
        enqueue(toWire(plain, initial: initNow))
    }

    /// 身份读取：`cmd=0x5B idx=0`（明文，实测本机可用）
    func identify(timeout: TimeInterval = 2.0, completion: @escaping (Result<Identity, Failure>) -> Void) {
        guard isReady else {
            completion(.failure(BleClient.Failure(message: "未就绪")))
            return
        }
        if pending != nil {
            completion(.failure(BleClient.Failure(message: "上一条请求还没结束")))
            return
        }
        arm(match: { cmd, _, _ in cmd == 0x5B }, timeout: timeout, tag: "身份读取 0x5B", initial: true,
            completion: { r in
                switch r {
                case .failure(let f): completion(.failure(f))
                case .success(let reply):
                    let data = reply.data
                    guard data.count >= 30 else {
                        completion(.failure(BleClient.Failure(
                            message: "0x5B 应答太短（\(data.count) B），需要 authParam(16)+SN(14)")))
                        return
                    }
                    let snData = data.subdata(in: 16..<30)
                    let sn = String(data: snData, encoding: .ascii)?
                        .replacingOccurrences(of: "\0", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .uppercased() ?? ""
                    guard sn.count >= 4 else {
                        completion(.failure(BleClient.Failure(message: "SN 解析失败：\(sn.debugDescription)")))
                        return
                    }
                    // reply.idx 就是 savedKey 标志（0 = 未存密码，非 0 = 已存）
                    self.authParam = data.subdata(in: 0..<16)
                    self.serialBytes = snData
                    completion(.success(Identity(serial: sn, savedKey: reply.idx != 0, authParamLen: 16)))
                }
            })
        let plain = Self.plainFrame(cmd: 0x5B, idx: 0x00, dst: 0x04)
        enqueue(toWire(plain, initial: true))
    }

    /// 用 16 位 BLE 密码做 Encryption2 认证（`0x5D` + 序列号）。成功后才能读寄存器 / IAP。
    func authenticate(password: String, timeout: TimeInterval = 6,
                      completion: @escaping (Result<Void, Failure>) -> Void) {
        guard let c = crypto else {
            completion(.failure(BleClient.Failure(message: "尚未连接（无加密上下文）")))
            return
        }
        guard authParam.count == 16, serialBytes.count == 14 else {
            completion(.failure(BleClient.Failure(message: "先读身份 0x5B（需要 authParam 与序列号）")))
            return
        }
        let pw = Array(password.utf8)
        guard pw.count == 16 else {
            completion(.failure(BleClient.Failure(message: "密码必须是 16 字节（当前 \(pw.count)）")))
            return
        }
        c.establish(password16: pw, auth16: [UInt8](authParam))
        txCounter = 2
        highestReceived = -1
        useInitialFrame = false
        authenticated = false
        ignoreMacMismatch = true
        request(cmd: 0x5D, idx: 0, data: serialBytes, dst: 0x04, initial: false, timeout: timeout) { [weak self] r in
            guard let self else { return }
            self.ignoreMacMismatch = false
            switch r {
            case .failure(let f):
                completion(.failure(f))
            case .success(let rep):
                guard rep.idx == 1 else {
                    completion(.failure(BleClient.Failure(message: "车辆拒绝认证 status=\(rep.idx)")))
                    return
                }
                self.authenticated = true
                self.log("Encryption2 认证通过")
                completion(.success(()))
            }
        }
    }

    /// 临时配对（对齐 VehicleBleClient.pair()）：
    /// 1) 随机 32B secret，establish(secret[0..16], authParam)，counter=2
    /// 2) 每 510 ms 加密发 3 次 `0x5D + SN`
    /// 3) establishPairing(authParam)：key = SHA1(BLE名末16字节 || authParam)
    /// 4) 发 `0x5C + secret(32B)`，等车辆按键确认（回帧 idx == 1）
    /// 5) 用 secret 重新 establish，再 `0x5D + SN` 认证 → authenticated
    func pair(timeout: TimeInterval = 60, completion: @escaping (Result<String, Failure>) -> Void) {
        guard let c = crypto else {
            completion(.failure(BleClient.Failure(message: "尚未连接（无加密上下文）")))
            return
        }
        guard authParam.count == 16, serialBytes.count == 14 else {
            completion(.failure(BleClient.Failure(message: "先读身份 0x5B（需要 authParam 与序列号）")))
            return
        }
        guard pending == nil else {
            completion(.failure(BleClient.Failure(message: "上一条请求还没结束")))
            return
        }
        var secret = [UInt8](repeating: 0, count: 32)
        for i in 0..<32 { secret[i] = UInt8.random(in: 0...255) }
        c.establish(password16: Array(secret[0..<16]), auth16: [UInt8](authParam))
        txCounter = 2
        highestReceived = -1
        useInitialFrame = false
        authenticated = false
        log("临时配对：开始（随机密钥已生成，先发 3 次 0x5D）")

        var sent = 0
        func sendAuth() {
            if sent >= 3 { pairingRequest(); return }
            let plain = Self.plainFrame(cmd: 0x5D, idx: 0, data: serialBytes, dst: 0x04)
            enqueue(toWire(plain, initial: false))
            sent += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.51) { sendAuth() }
        }

        func pairingRequest() {
            c.establishPairing(auth16: [UInt8](authParam))
            rxBuffer = Data()
            highestReceived = -1
            ignoreMacMismatch = true
            onPairStatus?("配对请求已发送，请在车辆按键上确认（最多 \(Int(timeout)) 秒）…")
            // 0x5C idx=0 是"车辆已收到请求、等按键确认"的进度帧；只有 idx=1 才是确认结果，
            // 旧版没有 requireIdx 约束，会把这个进度帧当成请求完成并误报"车辆拒绝临时配对 status=0"。
            request(cmd: 0x5C, idx: 0, data: Data(secret), dst: 0x04, initial: false, timeout: timeout, requireIdx: 0x01) { [weak self] r in
                guard let self else { return }
                self.ignoreMacMismatch = false
                switch r {
                case .failure(let f):
                    completion(.failure(f))
                case .success(let rep):
                    guard rep.idx == 1 else {
                        completion(.failure(BleClient.Failure(message: "车辆拒绝临时配对 status=\(rep.idx)")))
                        return
                    }
                    self.log("车辆已确认配对，切换新密钥并认证…")
                    c.establish(password16: Array(secret[0..<16]), auth16: [UInt8](self.authParam))
                    self.rxBuffer = Data()
                    self.highestReceived = -1
                    self.ignoreMacMismatch = true
                    self.request(cmd: 0x5D, idx: 0, data: self.serialBytes, dst: 0x04, initial: false, timeout: 6) { r2 in
                        self.ignoreMacMismatch = false
                        switch r2 {
                        case .failure(let f):
                            completion(.failure(f))
                        case .success(let rep2):
                            guard rep2.idx == 1 else {
                                completion(.failure(BleClient.Failure(message: "配对后认证被拒 status=\(rep2.idx)")))
                                return
                            }
                            self.authenticated = true
                            let keyHex = Array(secret[0..<16]).map { String(format: "%02x", $0) }.joined()
                            self.log("✅ 临时配对成功并已认证")
                            completion(.success(keyHex))
                        }
                    }
                }
            }
        }
        sendAuth()
    }

    /// 串行读热点三件套（SSID → 口令 → IP）。必须逐条等应答，不能连发。
    func readApInfo(timeout: TimeInterval = 3.5,
                    progress: @escaping (String) -> Void,
                    completion: @escaping (Result<(ssid: String, pass: String, ip: String), Failure>) -> Void) {
        progress("读 SSID（0xE3，\(Self.lenSSID) B）…")
        readRegister(idx: Self.regSSID, len: Self.lenSSID, timeout: timeout) { r1 in
            switch r1 {
            case .failure(let f):
                completion(.failure(f)); return
            case .success(let d1):
                let ssid = Self.ascii(d1)
                guard !ssid.isEmpty else {
                    completion(.failure(BleClient.Failure(
                        message: "SSID 为空（回 \(d1.count) B）：仪表可能不支持 WiFi 高速刷写，或读长度不是 16")))
                    return
                }
                progress("SSID = \(ssid)；读口令（0xEB，\(Self.lenPass) B）…")
                self.readRegister(idx: Self.regPass, len: Self.lenPass, timeout: timeout) { r2 in
                    switch r2 {
                    case .failure(let f):
                        completion(.failure(f)); return
                    case .success(let d2):
                        let pass = Self.ascii(d2)
                        progress("口令已取到（\(d2.count) B，不回显）；读 IP（0xEF，\(Self.lenIP) B）…")
                        self.readRegister(idx: Self.regIP, len: Self.lenIP, timeout: min(timeout, 3.0)) { r3 in
                            // IP 读不到不算致命：官方 App 同样回落 192.168.1.1
                            var ip = "192.168.1.1"
                            if case .success(let d3) = r3, d3.count >= 4 {
                                let b = [UInt8](d3)
                                let le = "\(b[3]).\(b[2]).\(b[1]).\(b[0])"
                                let be = "\(b[0]).\(b[1]).\(b[2]).\(b[3])"
                                // 设备按小端编码 192.168.1.1 为 01 01 A8 C0；两种都合理时优先以 192.168 开头的那一个
                                if le.hasPrefix("192.168") { ip = le }
                                else if be.hasPrefix("192.168") { ip = be }
                                else { ip = b[0] == 1 && b[3] == 192 ? le : be }
                            }
                            if pass.isEmpty { progress("⚠️ 口令为空（可能是 WPA2 密码全 0，或读失败）") }
                            completion(.success((ssid: ssid, pass: pass, ip: ip)))
                        }
                    }
                }
            }
        }
    }

    private static func ascii(_ d: Data) -> String {
        var bytes: [UInt8] = []
        for b in d {
            if b == 0 { break }
            guard b >= 0x20 && b < 0x7F else { break }
            bytes.append(b)
        }
        return String(bytes: bytes, encoding: .ascii) ?? ""
    }

    // MARK: 请求挂载与超时
    private func arm(match: @escaping (UInt8, UInt8, Data) -> Bool, timeout: TimeInterval, tag: String,
                     initial: Bool = false,
                     completion: @escaping (Result<Reply, Failure>) -> Void) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, let p = self.pending else { return }
            self.pending = nil
            self.log("⏱ \(tag) 超时 \(String(format: "%.1f", timeout)) s 无匹配回帧")
            p.done(.failure(BleClient.Failure(message: Self.diagnosis(tag: tag))))
        }
        pending = Pending(match: match, initial: initial, done: completion, work: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    private func failPending(_ f: Failure) {
        guard let p = pending else { return }
        pending = nil
        p.work.cancel()
        p.done(.failure(f))
    }

    /// 零回帧的分层排查提示（照项目实测结论，避免"再来一轮"）
    static func diagnosis(tag: String) -> String {
        """
        \(tag) 在超时前没有收到匹配回帧。按层排查：
        ① 通知订阅：必须是 Nordic 6E400003（6E400004/006 实测零回帧）；
        ② 明文/加密态：仪表被别的 App（官方/其它工具）认证过时，只收加密帧 —— 断电重启仪表后重试明文；
        ③ 写通道：写特征 6E400002 的属性要支持写（with/without response 都可能），iOS 满缓冲会静默丢弃，已加流控；
        ④ 请求形状：读必须带 1 字节长度（SSID 16 / 口令 8 / IP 4），不带长度设备完全不应答。
        """
    }

    // MARK: 写队列
    private func enqueue(_ d: Data) {
        txQueue.append(d)
        pump()
    }

    private func pump() {
        guard let p = peripheral, let c = wr, p.state == .connected else { return }
        while !txQueue.isEmpty {
            let next = txQueue[0]
            let maxLen = p.maximumWriteValueLength(for: writesNeedResponse ? .withResponse : .withoutResponse)
            if next.count > maxLen {
                txQueue.removeFirst()
                log("⚠️ 单帧 \(next.count) B 超过当前写入上限 \(maxLen) B，已丢弃")
                continue
            }
            if writesNeedResponse {
                if awaitingWriteResponse { return }
                awaitingWriteResponse = true
                txQueue.removeFirst()
                p.writeValue(next, for: c, type: .withResponse)
                return
            } else {
                guard p.canSendWriteWithoutResponse else { return }   // 等 peripheralIsReady
                txQueue.removeFirst()
                p.writeValue(next, for: c, type: .withoutResponse)
            }
        }
    }

    // MARK: CBCentralManagerDelegate
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        let s = stateDescription
        log(s); onState?(s)
        if c.state != .poweredOn && scanning {
            scanTimer?.invalidate(); scanTimer = nil
            scanning = false; onDevices?(found)
        }
        if c.state != .poweredOn {
            peripheral = nil; wr = nil; notifyReady = false
            failPending(BleClient.Failure(message: "蓝牙状态变为不可用"))
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let raw = (advName?.isEmpty == false ? advName : p.name) ?? ""
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = p.identifier.uuidString
        let rssi = RSSI.intValue
        peripherals[id] = p
        if let i = found.firstIndex(where: { $0.id == id }) {
            if rssi != 127 && rssi != 0 {
                found[i] = Dev(id: id, name: name.isEmpty ? found[i].name : name, rssi: rssi)
            } else if !name.isEmpty {
                found[i] = Dev(id: id, name: name, rssi: found[i].rssi)
            }
        } else {
            found.append(Dev(id: id, name: name.isEmpty ? "(未命名)" : name, rssi: rssi))
        }
        onDevices?(found)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        guard peripheral === p else { log("忽略非目标设备的连接回调"); return }
        p.delegate = self
        crypto = NinebotCrypto(bluetoothName: p.name ?? "")
        useInitialFrame = true
        txCounter = 2
        highestReceived = -1
        authenticated = false
        authParam = Data(); serialBytes = Data()
        log("已连接，发现服务…")
        p.discoverServices(nil)
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        if peripheral === p { peripheral = nil }
        wr = nil; notifyReady = false; notifyChannel = nil
        crypto = nil; useInitialFrame = true; authenticated = false
        let why = error?.localizedDescription ?? "原因未知"
        log("连接失败：\(why)")
        onDisconnected?("连接失败 \(why)")
        if let next = pendingConnect { pendingConnect = nil; startConnect(next) }
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        let wasTarget = peripheral === p
        if wasTarget { peripheral = nil; wr = nil; notifyReady = false; notifyChannel = nil
                       txQueue.removeAll(); rxBuffer = Data()
                       crypto = nil; useInitialFrame = true; authenticated = false }
        failPending(BleClient.Failure(message: "连接已断开"))
        if let next = pendingConnect {
            pendingConnect = nil
            log("旧连接已释放，连接新设备…")
            startConnect(next)
            return
        }
        if wasTarget {
            onDisconnected?("断开 \(error?.localizedDescription ?? "")")
        }
    }

    // MARK: CBPeripheralDelegate
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        if let error { failCompatibility("发现服务失败：\(error.localizedDescription)"); return }
        var altNotifies: [CBCharacteristic] = []
        for s in p.services ?? [] {
            for ch in s.characteristics ?? [] {
                if ch.uuid == Self.wrUUID {
                    wr = ch
                    let prop = ch.properties
                    writesNeedResponse = !prop.contains(.writeWithoutResponse) && prop.contains(.write)
                    log("写特征 6E400002：\(prop.contains(.writeWithoutResponse) ? "无应答写" : "有应答写")")
                }
                if ch.uuid == Self.ntfUUID {
                    p.setNotifyValue(true, for: ch)          // 主通道
                }
                if ch.uuid == Self.altNotiA || ch.uuid == Self.altNotiB {
                    altNotifies.append(ch)
                }
            }
        }
        guard wr != nil else {
            failCompatibility("找不到 NUS 写特征 6E400002，这不是九号仪表的 NUS 通道")
            return
        }
        guard let chars = p.services?.flatMap({ $0.characteristics ?? [] }),
              chars.contains(where: { $0.uuid == Self.ntfUUID }) else {
            // 只有九号自定义通知特征：实测零回帧，但订阅后仍可能可用——如实告警而不是直接判死
            if altNotifies.isEmpty {
                failCompatibility("没有可用的通知特征，收不到设备应答")
            } else {
                log("⚠️ 只有九号自定义通知特征（004/006），实测这组组合零回帧；仍尝试订阅")
                for ch in altNotifies { p.setNotifyValue(true, for: ch) }
            }
            return
        }
        log("已找到写特征与 6E400003，等待订阅完成…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak p] in
            guard let self, let p, self.peripheral === p, !self.notifyReady else { return }
            self.failCompatibility("6E400003 订阅 5 秒未完成（设备拒绝通知或连接已断）")
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        if let error {
            log("订阅 \(ch.uuid.uuidString) 失败：\(error.localizedDescription)")
            if ch.uuid == Self.ntfUUID {
                failCompatibility("6E400003 订阅失败：\(error.localizedDescription)")
            }
            return
        }
        guard ch.isNotifying else { return }
        if ch.uuid == Self.ntfUUID {
            notifyChannel = ch.uuid
            notifyReady = true
            log("订阅完成 6E400003（唯一实测有回帧的通道）")
            if wr != nil { onConnected?(p.name ?? "(未命名)") }
        } else {
            log("订阅完成 \(ch.uuid.uuidString)（非 003，仅备用）")
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) {
        pump()
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        if writesNeedResponse {
            awaitingWriteResponse = false
            if let error { log("有应答写失败：\(error.localizedDescription)") }
            pump()
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        if let error { log("通知读取失败：\(error.localizedDescription)"); return }
        guard let d = ch.value, !d.isEmpty else { return }
        feed(d)
    }

    // MARK: 接收缓冲 + 切帧
    /// 追加到缓冲，按 `5A A5 len` 切出所有完整帧；校验失败只丢 1 字节重扫（不吞后续帧）
    private func feed(_ d: Data) {
        rxBuffer.append(d)
        var guardCount = 0
        while rxBuffer.count >= 3 {
            guardCount += 1
            if guardCount > 4096 { rxBuffer.removeAll(); log("⚠️ 接收缓冲异常，已清空"); return }
            if rxBuffer[0] != 0x5A || rxBuffer[1] != 0xA5 {
                rxBuffer.removeFirst()
                continue
            }
            let ln = Int(rxBuffer[2])
            let total = 13 + ln                                 // Encryption2：明文 7+len，线上 13+len
            if rxBuffer.count < total { return }
            let wire = [UInt8](rxBuffer.prefix(total))
            rxBuffer.removeFirst(total)
            dispatch(wire)
        }
    }

    private func dispatch(_ wire: [UInt8]) {
        guard let p = pending, let c = crypto else { return }
        let plain: [UInt8]
        if p.initial {
            plain = c.decryptInitial(wire)
        } else {
            let df = c.decryptFrame(wire)
            if !df.valid {
                if ignoreMacMismatch {
                    log("忽略配对/切换密钥期间的旧会话响应帧（MAC 不匹配）")
                    return
                }
                log("⚠️ 车辆响应 MAC 校验失败，丢弃")
                return
            }
            if df.counter <= highestReceived { return }
            highestReceived = df.counter
            if txCounter <= df.counter { txCounter = df.counter + 1 }
            plain = df.plain
        }
        guard plain.count >= 7, plain.count == Int(plain[2]) + 7 else {
            log("⚠️ 车辆响应长度字段不一致，丢弃")
            return
        }
        let ln = Int(plain[2])
        let cmd = plain[5], idx = plain[6]
        let data = ln > 0 ? Data(plain[7..<(7 + ln)]) : Data()
        onReply?(cmd, idx, data)
        if cmd == 0x5C && idx == 0 {
            onPairStatus?("车辆已收到配对请求，等待在车辆/仪表上按键确认…")
        }
        if p.match(cmd, idx, data) {
            pending = nil
            p.work.cancel()
            p.done(.success(Reply(idx: idx, data: data)))
        }
        if cmd == 0x05 {
            log(String(format: "写 ACK idx=0x%02X result=0x%02X", idx, ln > 0 ? data[0] : 0))
        }
    }

    // MARK: 工具

    private func failCompatibility(_ why: String) {
        log("连接不可用：\(why)")
        wr = nil; notifyReady = false; notifyChannel = nil
        failPending(BleClient.Failure(message: why))
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral = nil
        onIncompatible?(why)
        onDisconnected?("不兼容 \(why)")
    }

    private func log(_ s: String) { onLog?(s) }
}

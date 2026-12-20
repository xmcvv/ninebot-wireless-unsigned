import SwiftUI
import UniformTypeIdentifiers

// 入口改为 UIKit 生命周期（见 AppMain.swift：AppDelegate + SceneDelegate + UIHostingController）

/// 界面 + 流程编排。所有对外回调都要回到主线程再改 @Published。
final class AppModel: ObservableObject {
    @Published var logText = ""
    @Published var status = "蓝牙：未扫描 ｜ WiFi：未连接"
    @Published var bleState = "蓝牙：状态未知，稍候"
    @Published var scanning = false
    @Published var devices: [BleClient.Dev] = []
    @Published var identityText = "未识别（连上后自动读 0x5B）"
    @Published var blePassword = ""
    @Published var bleAuthed = false
    @Published var apSSID = ""
    @Published var apPass = ""
    @Published var apIP = OtaClient.defaultHost
    @Published var bleConnected = false
    @Published var linkReady = false
    @Published var pairStep = "1/4 扫描 → 2/4 连接并识别 → 3/4 读热点 → 4/4 加入热点"
    @Published var otaState = "待机"
    @Published var otaPct: Double = 0
    @Published var verify = true
    @Published var doReset = true
    @Published var beginModeIdx = 0
    @Published var windowText = "0"
    @Published var backupState = "流程：连 16868 → 轮询 FTP 29421 → LIST /dev → 白名单节点下载"
    @Published var backupNodes: [FtpClient.Node] = []
    @Published var otaInfo = "（未选择 OTA 包）"
    @Published var pkgSummary = "（未选包时不体检）"
    @Published var pkgIsTFT = false
    @Published var libStatus: [String: String] = [:]
    @Published var themeInfo = ""
    @Published var libBusy = false
    @Published var otaArmed = false
    /// 0 = WiFi 16868，1 = BLE IAP（DIS 0x01 / TFT 0x23）
    @Published var flashMode = 0
    @Published var loadedKind: FwKind?
    @Published var loadedBoard: UInt8?
    @Published var bundledStatus: [String: String] = [:]
    @Published var themeRid = "0x25F"
    @Published var themeVer = "0x050F"
    @Published var themeState = "主题包上传（0x76/0x77/0x78/0x8B）需先整片备份背面资源片"
    @Published var iapState = "BLE IAP：DIS→0x01，TFT→0x23；先 probe 再刷"
    /// 侧载/未签名安装拿不到 hotspotconfiguration entitlement，自动加入会失败或异常 ⇒ 默认关闭，走系统手动加入
    @Published var allowAutoJoin = false

    let ble = BleClient()
    let backup = BackupService()
    private var otaBlob: Data?
    private let blobLock = NSLock()
    private var cancelled = false
    private let io = DispatchQueue(label: "net", qos: .userInitiated)

    var beginModes: [OtaClient.BeginMode] { [.legacy, .v3] }

    init() {
        ble.onLog = { [weak self] s in self?.log(s) }
        ble.onDevices = { [weak self] d in DispatchQueue.main.async {
            guard let self else { return }
            self.devices = d
            self.scanning = self.ble.scanning
            if !self.bleConnected {
                self.status = self.scanning ? "蓝牙：扫描中…（\(d.count) 台）" : "蓝牙：扫到 \(d.count) 台"
            }
        } }
        ble.onState = { [weak self] s in DispatchQueue.main.async { self?.bleState = s } }
        ble.onConnected = { [weak self] name in
            DispatchQueue.main.async {
                guard let self else { return }
                self.bleConnected = true
                self.linkReady = self.ble.isReady
                self.status = "蓝牙：已连接 \(name)（6E400003 订阅就绪）"
                self.identify()
            }
        }
        ble.onDisconnected = { [weak self] why in
            DispatchQueue.main.async {
                self?.bleConnected = false; self?.linkReady = false
                self?.bleAuthed = false
                self?.status = "蓝牙：已断开（\(why)）"
            }
        }
        ble.onIncompatible = { [weak self] why in
            DispatchQueue.main.async {
                self?.devices = []; self?.status = "蓝牙：目标不兼容（\(why)）"
                self?.linkReady = false; self?.bleAuthed = false
            }
        }
        ble.onReply = { [weak self] cmd, idx, data in
            let shown = data.isEmpty ? "" : data.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
            self?.log(String(format: "← cmd=0x%02X idx=0x%02X len=%d %@", cmd, idx, data.count, shown))
        }
        refreshLibrary()
        refreshBundled()
        ble.onPairStatus = { [weak self] s in self?.log("配对：" + s) }
        ble.onIdentity = { [weak self] ident in
            DispatchQueue.main.async {
                self?.identityText = "SN \(ident.serial) ｜ 代号 \(ident.modelCode)（\(ident.modelName)）｜ "
                    + (ident.savedKey ? "仪表已存 BLE 密码" : "仪表未存密码（明文口径可用）")
            }
        }
    }

    func log(_ s: String) {
        let ts = DateFormatter(); ts.dateFormat = "HH:mm:ss"
        let line = "[\(ts.string(from: Date()))] \(s)\n"
        if Thread.isMainThread { logText += line }
        else { DispatchQueue.main.async { self.logText += line } }
    }

    // MARK: 配对
    func scan() {
        if ble.scanning { cancelScan(); return }
        devices = []; scanning = true
        status = "蓝牙：扫描中…（\(ble.stateDescription)）"
        ble.scan()
    }
    func cancelScan() { ble.stopScan(); scanning = false; status = "蓝牙：已取消扫描"; log("已取消扫描") }
    func connect(_ d: BleClient.Dev) {
        status = "蓝牙：连接 \(d.name) …"
        ble.connect(d)
    }

    /// 自动身份识别（连上就做）：同时兼作"明文通道可用性"探针
    /// 临时配对：随机密钥 → 车辆按键确认（对齐 NinebotDebug 的 pair()）
    func pairBle() {
        guard ble.isReady else { log("蓝牙未就绪，先连接并等订阅完成"); return }
        log("开始临时配对（需要在车辆/仪表上按键确认）…")
        ble.pair { r in
            DispatchQueue.main.async {
                switch r {
                case .success(let keyHex):
                    self.bleAuthed = true
                    self.log("✅ 临时配对成功并已认证。新密钥(16B hex，请保存)= \(keyHex)")
                case .failure(let f):
                    self.log("❌ 临时配对失败：\(f.message)")
                }
            }
        }
    }

    /// Encryption2 认证：16 位 BLE 密码（仪表配对时设的密码）
    func authenticateBle() {
        guard ble.isReady else { log("蓝牙未就绪，先连接并等 6E400003 订阅完成"); return }
        let pw = blePassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pw.utf8.count == 16 else {
            log("BLE 密码必须是 16 个 ASCII 字符（当前 \(pw.utf8.count)）")
            return
        }
        log("开始 Encryption2 认证…")
        ble.authenticate(password: pw) { r in
            DispatchQueue.main.async {
                switch r {
                case .success:
                    self.bleAuthed = true
                    self.log("✅ Encryption2 认证通过，现在可以读寄存器 / 刷写")
                case .failure(let f):
                    self.bleAuthed = false
                    self.log("❌ 认证失败：\(f.message)")
                }
            }
        }
    }

    /// 写入前白名单校验：只允许内置清单里的包，且包类型与目标板必须一致
    private func verifyFlashTarget(kind: FwKind, board: UInt8, blob: Data) -> Bool {
        let sha = PackageInspector.sha256(blob).lowercased()
        guard let item = FirmwareBundle.items.first(where: { $0.sha256.lowercased() == sha }) else {
            log("⛔ 拒绝：这个包的 sha256 不在内置白名单里（\(sha.prefix(16))…），不允许刷写")
            return false
        }
        guard item.kind == kind else {
            log("⛔ 拒绝：包类型不符（文件是 \(item.kind.title)，当前选的是 \(kind.title)）")
            return false
        }
        guard item.board == board else {
            log("⛔ 拒绝：目标板不符（清单要求 0x\(String(format: "%02X", item.board ?? 0))，当前 0x\(String(format: "%02X", board))）")
            return false
        }
        log("✅ 白名单校验通过：\(item.name)（\(item.bytes) B，sha256 \(sha.prefix(16))…）→ 板 0x\(String(format: "%02X", board))")
        return true
    }

    func identify() {
        pairStep = "已连接，正在读身份 0x5B …"
        ble.identify { [weak self] r in
            guard let self else { return }
            DispatchQueue.main.async {
                switch r {
                case .success(let ident):
                    self.ble.onIdentity?(ident)
                    self.pairStep = "身份已识别：\(ident.serial)（\(ident.modelName)）"
                    self.linkReady = true
                case .failure(let f):
                    self.linkReady = self.ble.isReady
                    self.pairStep = "0x5B 无应答：明文通道可能被加密态挡（重启仪表后重试）"
                    self.log("身份读取失败：\(f.message)")
                }
            }
        }
    }

    /// 读热点：SSID 16 B / 口令 8 B / IP 4 B，串行等应答（旧版连发 + 8 B SSID 是主要故障点）
    func readAp() {
        guard ble.authenticated else { log("未完成 Encryption2 认证：先输入 16 位 BLE 密码并点「认证」"); return }
        guard ble.isReady else { log("先连接并等 6E400003 订阅完成"); return }
        pairStep = "读热点中…"
        ble.readApInfo(progress: { [weak self] s in self?.log(s) }, completion: { [weak self] r in
            guard let self else { return }
            DispatchQueue.main.async {
                switch r {
                case .success(let info):
                    self.apSSID = info.ssid
                    self.apPass = info.pass
                    self.apIP = info.ip
                    DeviceNet.host = info.ip
                    self.pairStep = "热点已读到：\(info.ssid) ｜ 设备 \(info.ip)"
                    self.log("SSID=\(info.ssid) 口令长度=\(info.pass.count) 设备IP=\(info.ip)（口令不回显）")
                case .failure(let f):
                    self.pairStep = "读热点失败"
                    self.log("读热点失败：\(f.message)")
                }
            }
        })
    }

    func joinWifi() {
        guard !apSSID.isEmpty else { log("先读热点或手填 SSID"); return }
        DeviceNet.host = apIP.isEmpty ? OtaClient.defaultHost : apIP
        DispatchQueue.main.async { self.pairStep = "加入热点 \(self.apSSID) …" }
        guard allowAutoJoin else {
            // 未签名/侧载安装通常没有 hotspotconfiguration entitlement：直接用系统手动加入 + 探测，避免异常
            WifiJoiner.probeAfterManualJoin(host: DeviceNet.host, port: OtaClient.port, ssid: apSSID,
                                            log: { self.log($0) }) { [weak self] out in
                guard let self else { return }
                DispatchQueue.main.async {
                    switch out {
                    case .joined(let m):
                        self.status = "WiFi：\(m)"; self.pairStep = "热点已就绪：\(DeviceNet.host):\(OtaClient.port)"; self.log(m)
                    case .needsManual(let m), .failed(let m):
                        self.status = "WiFi：待手动加入"; self.pairStep = "请到 设置→Wi-Fi 手动加入 \(self.apSSID)"
                        self.log(m)
                    }
                }
            }
            return
        }
        WifiJoiner.join(ssid: apSSID, passphrase: apPass, host: DeviceNet.host, port: OtaClient.port) { [weak self] out in
            guard let self else { return }
            DispatchQueue.main.async {
                switch out {
                case .joined(let m):
                    self.status = "WiFi：\(m)"
                    self.pairStep = "热点已就绪：\(DeviceNet.host):\(OtaClient.port)"
                    self.log(m)
                case .needsManual(let m):
                    self.status = "WiFi：需要手动加入"
                    self.pairStep = "手动加入热点后回到本页继续"
                    self.log(m)
                case .failed(let m):
                    self.status = "WiFi：失败"
                    self.log(m)
                }
            }
        }
    }

    func openWifiSettings() { WifiJoiner.openWifiSettings() }

    // MARK: OTA
    func loadOta(_ url: URL) {
        io.async {
            let got = url.startAccessingSecurityScopedResource()
            defer { if got { url.stopAccessingSecurityScopedResource() } }
            do {
                let d = try Data(contentsOf: url)
                self.applyBlob(d, name: url.lastPathComponent)
            } catch { self.log("读文件失败 \(error.localizedDescription)") }
        }
    }

    /// 统一入口：落 blob + 体检 + 更新界面
    private func applyBlob(_ d: Data, name: String) {
        blobLock.lock(); otaBlob = d; blobLock.unlock()
        let info = PackageInspector.inspect(d)
        let known = FirmwareBundle.items.first(where: { $0.sha256.lowercased() == info.sha256.lowercased() })
        let line = "\(name) ｜ \(d.count) B ｜ md5 \(info.md5)"
        DispatchQueue.main.async {
            self.otaInfo = line
            self.pkgSummary = info.summary
            self.pkgIsTFT = info.isTftOta
            self.loadedKind = known?.kind
            self.loadedBoard = known?.board
            self.otaArmed = false
        }
        log("已载入 " + line)
        log("包体检：\(info.kind) ｜ 版本 tag \(info.versionTag) ｜ 条目 \(info.entries.count)")
        if let k = known {
            log("白名单命中：\(k.name)（\(k.kind.title) ｜ 板 0x\(String(format: "%02X", k.board ?? 0))）")
        } else {
            log("⚠️ 该 sha256 不在内置白名单：BLE IAP 会拒绝；WiFi 16868 只按 D2X5+ZIP 体检放行")
        }
        if !info.isTftOta {
            if known?.kind == .theme {
                log("ℹ️ 这是 NTM1 主题包：只能走「上传主题」，不能进 16868 / IAP")
            } else {
                log("ℹ️ 非 D2X5+ZIP：16868 通道拒收；若白名单命中（DIS 或 Ninebot TEA 加密的官方 TFT 包）请改走 BLE IAP")
            }
        }
    }

    // MARK: 固件库
    func refreshLibrary() {
        var s: [String: String] = [:]
        for item in FirmwareLibrary.catalog {
            switch FirmwareLibrary.cacheState(item) {
            case .missing: s[item.id] = "未下载"
            case .cached(let p): s[item.id] = "已缓存 ✓ \(p)…"
            case .mismatch(let p): s[item.id] = "缓存哈希不符（\(p)…），请重下"
            }
        }
        DispatchQueue.main.async { self.libStatus = s }
    }

    func download(_ item: FirmwareItem) {
        guard !libBusy else { log("上一个下载还没结束"); return }
        libBusy = true
        libStatus[item.id] = "下载中…"
        io.async {
            do {
                let url = try FirmwareLibrary.download(item, progress: { self.log($0) })
                self.log("落地：\(url.path)")
                DispatchQueue.main.async { self.libStatus[item.id] = "已缓存 ✓" ; self.libBusy = false }
                if !item.isTheme { self.loadCached(item) }
            } catch {
                self.log("下载失败：\(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.libStatus[item.id] = "失败：\(error.localizedDescription)"
                    self.libBusy = false
                }
            }
        }
    }

    func loadCached(_ item: FirmwareItem) {
        guard !item.isTheme else { inspectTheme(item); return }
        io.async {
            do {
                let url = try FirmwareLibrary.localURL(item)
                let d = try Data(contentsOf: url)
                self.applyBlob(d, name: item.fileName)
                DispatchQueue.main.async { self.libStatus[item.id] = "已载入烧写页" }
            } catch {
                self.log("读取缓存失败：\(error.localizedDescription)")
            }
        }
    }

    func inspectTheme(_ item: FirmwareItem) {
        io.async {
            guard let url = try? FirmwareLibrary.localURL(item),
                  FileManager.default.fileExists(atPath: url.path) else {
                self.log("主题包还没下载：先点「下载」")
                return
            }
            let desc = PackageInspector.describeNTM(url)
            self.log(desc)
            DispatchQueue.main.async { self.themeInfo = desc }
        }
    }

    // MARK: 内置固件（打包在 App 里）
    func loadBundled(_ item: BundledFirmware) {
        io.async {
            do {
                let l = try FirmwareBundle.load(item)
                self.applyBlob(l.data, name: item.name)
                let sha = l.sha256OK ? "sha256 ✓" : "sha256 ✗（与内置清单不符，别刷）"
                self.log("\(item.name)：\(l.data.count) B，\(sha)")
                DispatchQueue.main.async {
                    self.loadedKind = item.kind
                    self.loadedBoard = item.board
                    self.bundledStatus[item.id] = (l.sha256OK ? "已载入 ✓ " : "哈希不符 ✗ ") + "\(l.data.count) B"
                    if item.kind == .theme { self.themeState = "已载入主题包 \(item.name)" }
                }
            } catch {
                self.log("内置固件载入失败：\(error.localizedDescription)")
                DispatchQueue.main.async { self.bundledStatus[item.id] = "载入失败：\(error.localizedDescription)" }
            }
        }
    }

    func refreshBundled() {
        var s: [String: String] = [:]
        for it in FirmwareBundle.items {
            guard let u = FirmwareBundle.url(it), FileManager.default.fileExists(atPath: u.path) else {
                s[it.id] = "❌ App 包里没有"
                continue
            }
            do {
                let d = try Data(contentsOf: u, options: .mappedIfSafe)
                let h = PackageInspector.sha256(d).lowercased()
                s[it.id] = h == it.sha256.lowercased()
                    ? "内置 ✓ \(d.count) B"
                    : "❌ 内置哈希不符（\(d.count) B），禁止刷写"
            } catch {
                s[it.id] = "❌ 内置文件读失败"
            }
        }
        DispatchQueue.main.async { self.bundledStatus = s }
    }

    // MARK: BLE IAP 刷写（DIS 0x01 / TFT 0x23）
    func armIap() {
        guard let blob = currentBlob() else { log("先载入一个包"); return }
        let board = loadedBoard ?? (pkgIsTFT ? 0x23 : 0x01)
        guard let kind = loadedKind else {
            log("未知包类型：这个包的 sha256 不在内置白名单里，不允许 BLE IAP")
            return
        }
        guard kind != .theme else { log("主题包走「上传主题」，不要走 IAP"); return }
        guard ble.isReady, ble.authenticated else {
            log("BLE 未就绪/未认证：先连接 + 等 6E400003 订阅 + 完成 Encryption2 认证")
            return
        }
        guard verifyFlashTarget(kind: kind, board: board, blob: blob) else { return }
        log("待命：\(kind.title) → 0x\(String(format: "%02X", board))，\(blob.count) B；再点「确认 IAP 刷写」")
        otaArmed = true
    }

    func startIap() {
        guard let blob = currentBlob() else { log("先载入包"); return }
        guard let kind = loadedKind else { log("未知包类型（从固件库载入内置包）"); return }
        let board = loadedBoard ?? (kind == .tft ? 0x23 : 0x01)
        guard kind != .theme else { log("主题包走「上传主题」，不要走 IAP"); return }
        guard ble.isReady else { log("蓝牙未就绪（先完成连接 + 6E400003 订阅）"); return }
        guard ble.authenticated else { log("未完成 Encryption2 认证：先输入 16 位 BLE 密码并点「认证」"); return }
        guard verifyFlashTarget(kind: kind, board: board, blob: blob) else { return }
        guard otaArmed else { log("两步确认未完成：先点「准备」"); return }
        otaArmed = false
        let beginMD5 = (board == 0x23)      // TFT 用 size+md5；DIS 也可切 legacy
        iapState = "IAP 准备中…"
        Flasher.iap(data: blob, board: board, ble: ble,
                    options: Flasher.IapOptions(beginWithMD5: beginMD5),
                    log: { self.log($0) },
                    progress: { i, t in
                        DispatchQueue.main.async { self.otaPct = t > 0 ? Double(i) / Double(t) : 0; self.iapState = "IAP \(i)/\(t) 包" }
                    },
                    done: { ok, msg in
                        DispatchQueue.main.async { self.iapState = (ok ? "✅ " : "❌ ") + msg }
                        self.log((ok ? "IAP 完成：" : "IAP 失败：") + msg)
                        if !ok {
                            self.log("失败后仪表可能仍停在 IAP/升级态：可点「0x0A 退出 IAP」或给仪表断电重启；不要盲目重复刷写")
                        }
                    })
    }

    // MARK: 主题包上传（受控参考链路：0x76/0x77/0x78/0x8B）
    func uploadTheme() {
        guard let blob = currentBlob() else { log("先载入主题包（固件库 → EVA 战术蜂窝）"); return }
        guard ble.isReady else { log("蓝牙未就绪：先连接并等待通知通道"); return }
        guard ble.authenticated else { log("未完成 Encryption2 认证：先认证后写入"); return }
        let ridText = themeRid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let verText = themeVer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let rid = UInt32(ridText.replacingOccurrences(of: "0x", with: ""), radix: 16),
              let ver = UInt16(verText.replacingOccurrences(of: "0x", with: ""), radix: 16) else {
            log("拒绝上传：res_id / res_ver 必须明确填写十六进制值（例：0x25F / 0x050F）")
            return
        }
        do {
            try ReferenceContract.validateTheme(blob, resID: rid, resVer: ver)
        } catch {
            log("拒绝上传：主题包体检失败，\(error.localizedDescription)")
            return
        }
        let opts = Flasher.ThemeOptions(resType: 0x03, resID: rid, resVer: ver)
        log("主题上传已通过前置校验：命令 0x76→0x77→0x78→0x8B，id=0x\(String(format: "%X", rid)) ver=0x\(String(format: "%X", ver))，\(blob.count) B")
        themeState = "上传中…（严格按参考链路，任一步失败即中止）"
        Flasher.theme(data: blob, ble: ble, options: opts,
                      log: { self.log($0) },
                      progress: { i, t in
                          DispatchQueue.main.async { self.otaPct = t > 0 ? Double(i) / Double(t) : 0; self.themeState = "主题 \(i)/\(t) 包" }
                      },
                      done: { ok, msg in
                          DispatchQueue.main.async { self.themeState = (ok ? "✅ " : "❌ ") + msg }
                          self.log((ok ? "主题完成：" : "主题失败：") + msg)
                      })
    }

    var hasLoadedBlob: Bool {
        blobLock.lock(); defer { blobLock.unlock() }
        return otaBlob != nil
    }

    private func currentBlob() -> Data? {
        blobLock.lock(); defer { blobLock.unlock() }
        return otaBlob
    }

    func startOta() {
        blobLock.lock(); let blob = otaBlob; blobLock.unlock()
        guard let blob else { log("先选 OTA 包"); return }
        let info = PackageInspector.inspect(blob)
        guard info.isTftOta else {
            log("拒绝烧写：包格式 \(info.kind)。16868 只接受 D2X5+ZIP 的 TFT OTA 包；DIS 包请走 BLE IAP（板号 0x01）")
            return
        }
        guard ble.isReady, ble.authenticated else {
            log("⛔ WiFi 刷写前必须完成 BLE 连接、身份读取和 Encryption2 认证")
            return
        }
        guard let known = FirmwareBundle.items.first(where: {
            $0.sha256.lowercased() == info.sha256.lowercased()
        }), known.kind == .tft, known.board == 0x23 else {
            log("⛔ 拒绝：WiFi 16868 只允许内置白名单中的 TFT 包，当前包未命中白名单")
            return
        }
        guard verify else {
            log("⛔ 已拒绝：WiFi 刷写必须执行 VERIFY，不能关闭校验")
            return
        }
        guard otaArmed else {
            log("两步确认未完成：先点「① 准备烧写」看体检，再点「② 确认烧写」")
            return
        }
        otaArmed = false
        log("开烧前体检：\(info.summary)")
        cancelled = false
        let mode = beginModes[max(0, min(beginModeIdx, beginModes.count - 1))]
        let win = Int(windowText) ?? 0
        let vf = verify, rs = doReset
        DispatchQueue.main.async { self.otaPct = 0; self.otaState = "连接 \(DeviceNet.host):\(OtaClient.port) …" }
        io.async {
            let r = OtaClient.send(blob: blob, host: DeviceNet.host, beginMode: mode,
                                   allowedSha256: known.sha256, verify: vf, reset: rs, window: win,
                                   log: { self.log($0) },
                                   progress: { d, t in
                                       DispatchQueue.main.async {
                                           self.otaPct = t > 0 ? Double(d) / Double(t) : 0
                                           self.otaState = "传输 \(d)/\(t) 包"
                                       }
                                   },
                                   cancelled: { self.cancelled })
            let msg = (r.ok ? "完成：" : "失败：") + r.message
            DispatchQueue.main.async { self.otaState = msg }
            self.log(msg)
        }
    }

    /// 两步确认：先 arm（看体检），再点确认才真的发 BEGIN
    func armOta() {
        let blob = { () -> Data? in
            self.blobLock.lock(); defer { self.blobLock.unlock() }
            return self.otaBlob
        }()
        guard let blob else { log("先选 OTA 包"); return }
        let info = PackageInspector.inspect(blob)
        guard info.isTftOta else {
            log("不可烧写：\(info.kind)。16868 只接受 D2X5+ZIP 的 TFT OTA 包")
            return
        }
        guard ble.isReady, ble.authenticated else {
            log("⛔ WiFi 刷写前必须完成 BLE 连接、身份读取和 Encryption2 认证")
            return
        }
        guard let known = FirmwareBundle.items.first(where: {
            $0.sha256.lowercased() == info.sha256.lowercased()
        }), known.kind == .tft, known.board == 0x23 else {
            log("⛔ 拒绝：WiFi 16868 只允许内置白名单中的 TFT 包，当前包未命中白名单")
            return
        }
        otaArmed = true
        log("已待命：白名单 TFT \(known.name) → 0x23；再点「确认烧写」才发 BEGIN。体检：版本 tag \(info.versionTag)，条目 \(info.entries.count)，md5 条目 \(info.md5EntryCount)")
    }

    func stop() { cancelled = true; otaArmed = false; log("请求停止…") }

    // MARK: 备份
    func prepBackup() {
        cancelled = false
        DispatchQueue.main.async { self.backupState = "检查 16868 / FTP 状态…" }
        io.async {
            guard self.backup.enterUpgradeState(cancelled: { self.cancelled }, log: { self.log($0) }) else {
                DispatchQueue.main.async {
                    self.backupState = "FTP 没起来：设备大概不在升级态（仅连 16868 不会拉起 ftpd），或该机型不暴露 ftpd"
                }
                self.backup.leaveUpgradeState(); return
            }
            let r = self.backup.listDev(cancelled: { self.cancelled }, log: { self.log($0) })
            let review = BackupService.review(r.nodes)
            DispatchQueue.main.async {
                self.backupNodes = r.nodes
                let txt = review.allowed.map { "\($0.name)  \($0.size / 1024) KB" }.joined(separator: "\n")
                var head = txt.isEmpty ? "没有白名单内可备份节点" : "白名单可备份：\n" + txt
                head += "\n\n已跳过 \(review.rejected.count) 个节点（ap/ram/未知等，见日志）"
                if !r.complete { head += "\n⚠️ 列表不完整：\(r.error)" }
                self.backupState = head
            }
        }
    }

    func runBackup() {
        guard !backupNodes.isEmpty else { log("先执行 A 列出节点"); return }
        cancelled = false
        io.async {
            let pick = BackupService.review(self.backupNodes).allowed
            guard !pick.isEmpty else {
                DispatchQueue.main.async { self.backupState = "白名单内没有可下载节点（不做全 /dev 备份）" }
                return
            }
            let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let dir = base.appendingPathComponent("backup_\(Int(Date().timeIntervalSince1970))")
            let mf = self.backup.download(pick, dir: dir,
                                          log: { self.log($0) },
                                          progress: { s, d, t in
                                              DispatchQueue.main.async { self.backupState = "\(s) \(d)/\(t)" }
                                          },
                                          cancelled: { self.cancelled })
            self.backup.leaveUpgradeState()
            DispatchQueue.main.async {
                self.backupState = mf == nil ? "备份结束（manifest 写入失败）"
                    : "备份结束：\n\(mf!.path)\n（仅白名单分区，非整机）"
            }
        }
    }

    func leaveBackup() { io.async { self.backup.leaveUpgradeState(); self.log("已断开 16868") } }
}

struct ContentView: View {
    @StateObject var m = AppModel()
    @State private var tab = 0
    @State private var showPicker = false
    @State private var showQEMU = false

    var body: some View {
        NavigationView {
            VStack(spacing: 8) {
                Text(m.status).font(.footnote).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Picker("", selection: $tab) {
                    Text("配对").tag(0); Text("固件库").tag(1); Text("烧写").tag(2)
                    Text("备份").tag(3); Text("日志").tag(4)
                }.pickerStyle(.segmented)

                Group {
                    switch tab {
                    case 0: pairPage
                    case 1: libraryPage
                    case 2: otaPage
                    case 3: backupPage
                    default: logPage
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .padding(12)
            .navigationTitle("九号无线工具")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
        .sheet(isPresented: $showQEMU) { NinebotQEMUView() }
    }

    // MARK: 配对
    private var pairPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(m.bleState).font(.caption).foregroundColor(.secondary)
                Text(m.pairStep).font(.caption2).foregroundColor(.secondary)
                Text(m.identityText).font(.footnote)

                Button(m.scanning ? "扫描中…（点此取消）" : "1. 扫描蓝牙（不按名称过滤）") { m.scan() }
                    .buttonStyle(.borderedProminent)
                ForEach(m.devices) { d in
                    Button("\(d.name)   \(d.rssi) dBm   \(d.id.prefix(8))") { m.connect(d) }
                        .buttonStyle(.bordered)
                }

                Divider()
                Button("2. 重读身份 0x5B（SN / 是否已存密码）") { m.identify() }
                    .buttonStyle(.bordered)
                HStack {
                    SecureField("16 位 BLE 密码", text: $m.blePassword).textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button(m.bleAuthed ? "已认证 ✓" : "认证") { m.authenticateBle() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!m.linkReady)
                }
                Button("临时配对（车辆按键确认，无需密码）") { m.pairBle() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!m.linkReady)
                Text("必须先完成 Encryption2 认证（临时配对 或 16 位密码），读热点 / 刷写才会被允许").font(.caption2).foregroundColor(.secondary)
                Button("3. 读热点 SSID(16B) / 口令(8B) / IP(4B)") { m.readAp() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!m.linkReady)

                HStack {
                    TextField("SSID", text: $m.apSSID).textFieldStyle(.roundedBorder)
                    TextField("口令", text: $m.apPass).textFieldStyle(.roundedBorder)
                }
                HStack {
                    Text("设备 IP").font(.caption)
                    TextField("192.168.1.1", text: $m.apIP).textFieldStyle(.roundedBorder)
                        .keyboardType(.decimalPad)
                }
                Button("4. 加入设备热点（系统 DHCP）") { m.joinWifi() }
                    .buttonStyle(.borderedProminent)
                Toggle("允许 App 自动加入热点（需 hotspotconfiguration entitlement；侧载签名一般没有）",
                       isOn: $m.allowAutoJoin).font(.footnote)
                Button("打开 系统 Wi-Fi 设置（手动加入后回来点 4）") { m.openWifiSettings() }
                    .buttonStyle(.bordered)
                Text("设备 AP：\(m.apIP) ｜ SSID 是否完整很关键：旧版按 8 B 读会把 DIRECT-xxxxxxxx 截断成前半段，必然连不上")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
    }


    // MARK: 固件库（内置 MIUI 系固件/主题，来自第三方仓库）
    private var libraryPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("内置 MzMAX 固件（打在 App 包里，离线可用）").font(.subheadline).bold()
                ForEach(FirmwareBundle.items) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(item.name).font(.footnote).bold()
                            Text(item.kind.title).font(.caption2)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.15)).cornerRadius(4)
                            if let b = item.board { Text(String(format: "0x%02X", b)).font(.caption2) }
                        }
                        Text(item.note).font(.caption2).foregroundColor(.secondary)
                        Text(m.bundledStatus[item.id] ?? "内置").font(.caption2)
                            .foregroundColor(.secondary)
                        Button(item.kind == .theme ? "载入主题包" : "载入到烧写页") { m.loadBundled(item) }
                            .buttonStyle(.bordered)
                    }
                    Divider()
                }
                Button("刷新内置状态") { m.refreshBundled() }.buttonStyle(.bordered)
                Text("来源：\(FirmwareLibrary.sourceRepo)").font(.caption2).foregroundColor(.secondary)
                Text(FirmwareLibrary.sourceNote).font(.caption2).foregroundColor(.secondary)
                Text("固件在 App 里只做「下载→SHA-256 校验→缓存」，不打包进 App；缓存位于 Documents/FirmwareCache。")
                    .font(.caption2).foregroundColor(.secondary)
                Button("刷新内置状态") { m.refreshBundled() }.buttonStyle(.bordered)
                Button("启动 BES2600 TFT QEMU（仅本机模拟）") { showQEMU = true }
                    .buttonStyle(.borderedProminent)

                ForEach(FirmwareLibrary.catalog) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title).font(.subheadline).bold()
                        Text(item.note).font(.caption2).foregroundColor(.secondary)
                        Text("\(item.bytes) B ｜ sha256 \(item.sha256.prefix(16))…").font(.caption2)
                            .foregroundColor(.secondary)
                        Text(m.libStatus[item.id] ?? "未下载").font(.caption2)
                            .foregroundColor(.secondary)
                        HStack {
                            Button("下载/校验") { m.download(item) }.buttonStyle(.bordered)
                                .disabled(m.libBusy)
                            if item.isTheme {
                                Button("查看主题信息") { m.inspectTheme(item) }.buttonStyle(.bordered)
                            } else {
                                Button("载入到烧写页") { m.loadCached(item) }.buttonStyle(.borderedProminent)
                            }
                        }
                    }
                    Divider()
                }

                if !m.themeInfo.isEmpty {
                    Text(m.themeInfo).font(.system(.caption, design: .monospaced))
                }
                Text("说明：这两个 .bin 是 D2X5+ZIP 的 TFT OTA 包（包内 4 个 nuttx_* 镜像 + md5 一一对应），只能走 16868；"
                     + "NTM1 主题包走受控 0x76→0x77→0x78→0x8B；QEMU 只读取 Out 目录做本机模拟。")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
    }

    // MARK: 烧写
    private var otaPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(m.otaInfo).font(.footnote)
                Text(m.pkgSummary).font(.system(.caption2, design: .monospaced))
                    .foregroundColor(m.pkgIsTFT ? .secondary : .red)

                Button("选择本机固件/主题文件") { showPicker = true }
                    .fileImporter(isPresented: $showPicker, allowedContentTypes: [.zip, .data]) { r in
                        if case .success(let u) = r { m.loadOta(u) }
                    }

                Picker("刷写方式", selection: $m.flashMode) {
                    Text("WiFi 16868").tag(0); Text("BLE IAP").tag(1)
                }.pickerStyle(.segmented)
                .onChange(of: m.flashMode) { _ in m.otaArmed = false }

                if m.flashMode == 0 {
                    Picker("BEGIN 形体", selection: $m.beginModeIdx) {
                        Text("legacy(4B)").tag(0); Text("v3(长度+MD5)").tag(1)
                    }.pickerStyle(.segmented).font(.footnote)
                    HStack {
                        Text("窗口包数(0=自动)").font(.footnote)
                        TextField("0", text: $m.windowText).textFieldStyle(.roundedBorder)
                            .keyboardType(.numberPad).frame(width: 70)
                    }
                    Toggle("发送 VERIFY（校验）", isOn: $m.verify).font(.footnote)
                    Toggle("校验后发 RESET(0x0A) 触发刷写", isOn: $m.doReset).font(.footnote)
                    HStack {
                        if m.otaArmed {
                            Button("② 确认烧写（不可中断）") { m.startOta() }.buttonStyle(.borderedProminent)
                        } else {
                            Button("① 准备烧写（先看体检）") { m.armOta() }.buttonStyle(.borderedProminent)
                        }
                        Button("停止") { m.stop() }
                    }
                    Text(m.otaState).font(.footnote)
                    Text("目标 \(DeviceNet.host):\(OtaClient.port)")
                        .font(.caption2).foregroundColor(.secondary)
                } else {
                    Text("目标板：\(m.loadedBoard.map { String(format: "0x%02X", $0) } ?? "（未知，先载入内置包）")"
                         + (m.loadedKind == .theme ? " ｜ 主题包别走 IAP" : ""))
                        .font(.caption).foregroundColor(.secondary)
                    HStack {
                        if m.otaArmed {
                            Button("② 确认 IAP 刷写") { m.startIap() }.buttonStyle(.borderedProminent)
                        } else {
                            Button("① 准备 IAP（看目标板）") { m.armIap() }.buttonStyle(.borderedProminent)
                        }
                        Button("0x0A 退出 IAP") { m.ble.send(cmd: 0x0A, idx: 0) }
                    }
                    Text(m.iapState).font(.footnote)
                }

                Divider()
                Text("主题包上传（0x76→0x77→0x78→0x8B，落背面资源片）").font(.footnote).bold()
                HStack {
                    TextField("res_id 如 0x25F", text: $m.themeRid).textFieldStyle(.roundedBorder)
                    TextField("res_ver 如 0x50F", text: $m.themeVer).textFieldStyle(.roundedBorder)
                }.font(.footnote)
                Button("③ 受控上传主题包") { m.uploadTheme() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!m.bleConnected || !m.bleAuthed || m.loadedKind != .theme || !m.hasLoadedBlob)
                Text("仅允许 NTM1 + 声明大小一致的主题包；必须先连接、Encryption2 认证并明确填写 res_id/res_ver。按 0x76→0x77→0x78→0x8B，失败立即中止。")
                    .font(.caption2).foregroundColor(.secondary)
                Text(m.themeState).font(.caption2).foregroundColor(.secondary)

                ProgressView(value: m.otaPct)
                Spacer()
            }
        }
    }

    // MARK: 备份
    private var backupPage: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(m.backupState).font(.footnote)
            Button("A. 检查 FTP 状态并列出安全节点") { m.prepBackup() }.buttonStyle(.borderedProminent)
            Button("B. 下载白名单节点（不是全 /dev）") { m.runBackup() }.buttonStyle(.borderedProminent)
            Button("C. 结束升级态") { m.leaveBackup() }
            ScrollView { Text(m.backupState).font(.caption2).foregroundColor(.secondary) }
            Spacer()
        }
    }

    // MARK: 日志
    private var logPage: some View {
        VStack {
            ScrollView { Text(m.logText).font(.system(.caption, design: .monospaced)) }
            Button("清空日志") { m.logText = "" }
        }
    }
}

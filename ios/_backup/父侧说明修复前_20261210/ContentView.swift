import SwiftUI
import UniformTypeIdentifiers

@main
struct NinebotWirelessApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

final class AppModel: ObservableObject {
    @Published var logText = ""
    @Published var status = "蓝牙：未扫描 ｜ WiFi：未连接"
    @Published var bleState = "蓝牙：状态未知，稍候"
    @Published var scanning = false
    @Published var devices: [BleClient.Dev] = []
    @Published var apSSID = ""
    @Published var apPass = ""
    @Published var apIP = "192.168.1.1"
    @Published var bleConnected = false
    @Published var otaState = "待机"
    @Published var otaPct: Double = 0
    @Published var verify = false
    @Published var backupState = "流程：连 16868 → FTP 29421 → LIST /dev → 白名单节点下载"
    @Published var backupNodes: [FtpClient.Node] = []
    @Published var otaInfo = "（未选择 OTA 包）"

    let ble = BleClient()
    let backup = BackupService()
    private var otaBlob: Data?
    private var cancelled = false
    private let io = DispatchQueue(label: "net", qos: .userInitiated)

    init() {
        ble.onLog = { [weak self] s in self?.log(s) }
        ble.onDevices = { [weak self] d in DispatchQueue.main.async {
            guard let self else { return }
            self.devices = d
            self.scanning = self.ble.scanning
            if !self.bleConnected {
                self.status = self.scanning ? "蓝牙：扫描中…（\(d.count) 台）" : "蓝牙：扫到 \(d.count) 台（含未命名/未知）"
            }
        } }
        ble.onState = { [weak self] s in DispatchQueue.main.async { self?.bleState = s } }
        ble.onConnected = { [weak self] name in
            DispatchQueue.main.async { self?.bleConnected = true; self?.status = "蓝牙：已连接 \(name)（订阅就绪）" }
        }
        ble.onDisconnected = { [weak self] why in
            DispatchQueue.main.async { self?.bleConnected = false; self?.status = "蓝牙：已断开（\(why)）" }
        }
        ble.onIncompatible = { [weak self] why in
            DispatchQueue.main.async { self?.devices = []; self?.status = "蓝牙：目标不兼容（\(why)）" }
        }
        ble.onReply = { [weak self] cmd, idx, data in self?.handleReply(cmd: cmd, idx: idx, data: data) }
    }

    func log(_ s: String) {
        let ts = DateFormatter(); ts.dateFormat = "HH:mm:ss"
        let line = "[\(ts.string(from: Date()))] \(s)\n"
        DispatchQueue.main.async { self.logText += line }
    }

    private func handleReply(cmd: UInt8, idx: UInt8, data: Data) {
        let isSecret = (idx == 0xEB)
        let shown = isSecret ? "\(data.count) B（口令不在日志回显）"
                             : data.map { String(format: "%02x", $0) }.joined(separator: " ")
        log(String(format: "← cmd=0x%02X idx=0x%02X len=%d  %@", cmd, idx, data.count, shown))
        guard cmd == 0x04 else { return }
        switch idx {
        case 0xE3:
            apSSID = ascii(data); log("SSID = \(apSSID)")
        case 0xEB:
            apPass = ascii(data); log("口令已读取（\(data.count) B），已填入输入框，未写入日志")
        case 0xEF:
            if data.count >= 4 { apIP = "\(data[3]).\(data[2]).\(data[1]).\(data[0])" }
            log("设备 AP IP = \(apIP)")
        default: break
        }
    }

    private func ascii(_ d: Data) -> String {
        var s = ""
        for b in d { if b >= 0x20 && b < 0x7F { s.append(Character(UnicodeScalar(b)!)) } else { break } }
        return s
    }

    // MARK: 动作
    func scan() {
        if ble.scanning { cancelScan(); return }
        devices = []; scanning = true
        status = "蓝牙：扫描中…（\(ble.stateDescription)）"
        log("扫描 8 秒（不按名称过滤；再点一次可取消）")
        ble.scan()
    }
    func cancelScan() { ble.stopScan(); scanning = false; status = "蓝牙：已取消扫描"; log("已取消扫描") }
    func connect(_ d: BleClient.Dev) {
        status = "蓝牙：连接 \(d.name) …"
        ble.connect(d)
    }
    func readAp() {
        guard ble.isReady else { log("先连接设备，等写特征与通知订阅就绪后再读热点"); return }
        log("读热点：SSID idx=0xE3 / 口令 idx=0xEB / IP idx=0xEF")
        ble.readApInfo()
    }
    func joinWifi() {
        guard !apSSID.isEmpty else { log("先读热点或手填 SSID"); return }
        log("加入热点 \(apSSID) …（口令不回显）")
        WifiJoiner.join(ssid: apSSID, passphrase: apPass) { r in
            switch r {
            case .success(let m): DispatchQueue.main.async { self.status = "WiFi：\(m) ｜ 设备 192.168.1.1" }; self.log(m)
            case .failure(let e):
                DispatchQueue.main.async { self.status = "WiFi：失败" }
                self.log("加入失败：\(e.localizedDescription)；可在 设置→Wi-Fi 手动加入 \(self.apSSID)（口令见输入框）")
            }
        }
    }

    func loadOta(_ url: URL) {
        io.async {
            let got = url.startAccessingSecurityScopedResource()
            defer { if got { url.stopAccessingSecurityScopedResource() } }
            do {
                let d = try Data(contentsOf: url)
                self.otaBlob = d
                let info = "\(url.lastPathComponent) ｜ \(d.count) B ｜ md5 \(OtaClient.md5(d))"
                DispatchQueue.main.async { self.otaInfo = info }
                self.log("已载入 " + info)
            } catch { self.log("读文件失败 \(error.localizedDescription)") }
        }
    }

    func startOta() {
        guard let blob = otaBlob else { log("先选 OTA 包"); return }
        cancelled = false
        DispatchQueue.main.async { self.otaPct = 0; self.otaState = "连接 16868 …" }
        let vf = verify
        io.async {
            let r = OtaClient.send(blob: blob, verify: vf,
                                   log: { self.log($0) },
                                   progress: { d, t in
                                       DispatchQueue.main.async { self.otaPct = t > 0 ? Double(d) / Double(t) : 0
                                           self.otaState = "传输 \(d)/\(t) 包"
                                       }
                                   },
                                   cancelled: { self.cancelled })
            let msg = (r.ok ? "完成：" : "失败：") + r.message
            DispatchQueue.main.async { self.otaState = msg }
            self.log(msg)
        }
    }

    func stop() { cancelled = true; log("请求停止…") }

    func prepBackup() {
        cancelled = false
        DispatchQueue.main.async { self.backupState = "拉起升级态中…" }
        io.async {
            guard self.backup.enterUpgradeState(cancelled: { self.cancelled }, log: { self.log($0) }) else {
                DispatchQueue.main.async { self.backupState = "FTP 没起来：确认已连设备热点；该机型可能不暴露 ftpd（无解，如实失败）" }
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
                self.backupState = mf == nil ? "备份结束（manifest 写入失败）" : "备份结束：\n\(mf!.path)\n（仅白名单分区，非整机）"
            }
        }
    }

    func leaveBackup() { io.async { self.backup.leaveUpgradeState(); self.log("已断开 16868") } }
}

struct ContentView: View {
    @StateObject var m = AppModel()
    @State private var tab = 0
    @State private var showPicker = false

    var body: some View {
        NavigationView {
            VStack(spacing: 8) {
                Text(m.status).font(.footnote).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Picker("", selection: $tab) {
                    Text("配对").tag(0); Text("烧写").tag(1); Text("备份").tag(2); Text("日志").tag(3)
                }.pickerStyle(.segmented)

                Group {
                    switch tab {
                    case 0: pairPage
                    case 1: otaPage
                    case 2: backupPage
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
    }

    // MARK: 配对
    private var pairPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(m.bleState).font(.caption).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(m.scanning ? "扫描中…（点此取消）"
                                  : "1. 扫描蓝牙（不按名称过滤，未知/空名也列出）") { m.scan() }
                    .buttonStyle(.borderedProminent)
                ForEach(m.devices) { d in
                    Button("\(d.name)   \(d.rssi) dBm   \(d.id.prefix(8))") { m.connect(d) }
                        .buttonStyle(.bordered)
                }
                Button("2. 读取热点 SSID / 口令 / IP（需订阅就绪）") { m.readAp() }
                    .buttonStyle(.borderedProminent)
                HStack {
                    TextField("SSID", text: $m.apSSID).textFieldStyle(.roundedBorder)
                    TextField("口令", text: $m.apPass).textFieldStyle(.roundedBorder)
                }
                Button("3. 加入设备热点（DHCP 会自动分配 IP）") { m.joinWifi() }
                    .buttonStyle(.borderedProminent)
                Text("设备 AP：\(m.apIP)   SSID：\(m.apSSID)（口令见输入框，不写入日志）")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
    }

    // MARK: 烧写
    private var otaPage: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(m.otaInfo).font(.footnote)
            Button("选择 OTA 包（官方整包 zip）") { showPicker = true }
                .fileImporter(isPresented: $showPicker, allowedContentTypes: [.zip, .data]) { r in
                    if case .success(let u) = r { m.loadOta(u) }
                }
            Toggle("发送 VERIFY（legacy checksum32）", isOn: $m.verify).font(.footnote)
            HStack {
                Button("开始烧写") { m.startOta() }.buttonStyle(.borderedProminent)
                Button("停止") { m.stop() }
            }
            ProgressView(value: m.otaPct)
            Text(m.otaState).font(.footnote)
            Spacer()
        }
    }

    // MARK: 备份
    private var backupPage: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(m.backupState).font(.footnote)
            Button("A. 拉起升级态并列出 /dev") { m.prepBackup() }.buttonStyle(.borderedProminent)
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

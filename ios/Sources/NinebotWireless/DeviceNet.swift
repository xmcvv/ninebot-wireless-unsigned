import Foundation

/// 设备热点地址的唯一来源。
///
/// 旧版把 `192.168.1.1` 硬编码在 OtaClient/FtpClient/BackupService 三处，
/// 而 BLE 的 `0xEF` 寄存器本来就能读出真实 IP（官方 App 也用它）——读到了却不用，
/// 一旦设备改过网关地址，OTA/备份/探测就全部指向错地址。
enum DeviceNet {
    /// 由 BLE 读到的设备 AP 地址；默认 192.168.1.1（九号 D2X 出厂口径）
    static var host: String = OtaClient.defaultHost
    static let otaPort = 16868
    static let ftpPort = 29421

    static func reset() { host = OtaClient.defaultHost }
}

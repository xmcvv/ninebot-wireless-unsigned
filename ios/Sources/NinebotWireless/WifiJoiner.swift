import Foundation
import UIKit
import NetworkExtension
import SystemConfiguration

/// 连设备热点（Wi-Fi Direct GO / SoftAP，SSID 形如 `DIRECT-xxxxxxxx`，网关 192.168.1.1）。
///
/// 实测约束：
/// - 设备 AP 自带 DHCPD（`ps` 里有 `DHCPD_daemon wlan1`），手机走系统流程即可拿到 192.168.1.2；
/// - `0xE3` 读 SSID 同时会把仪表 Wi-Fi 拉进 GO SoftAP 模式，**热点出现有几秒延迟**，所以要按"先读→再连→连不上重试"；
/// - iOS 用 `NEHotspotConfiguration`：必须在**前台**调用，口令非法（空/长度不符）会直接抛异常（Swift 里无法 catch），
///   所以先本地校验口令形态；
/// - `joinOnce=false` 会留下持久配置，失败/超时需要 `removeConfiguration` 清掉，否则下次 apply 会报 alreadyAssociated/冲突；
/// - 连上无互联网热点后 iOS 仍可能优先走蜂窝，TCP 到 192.168.1.1 失败时按"蜂窝抢路由"口径提示用户。
final class WifiJoiner {

    enum JoinOutcome {
        case joined(String)            // 已连上且目标端口可达
        case needsManual(String)       // 权限/口令/前台限制 → 让用户到 设置→Wi-Fi 手动加入
        case failed(String)
    }

    /// 热点加入 + 可达性探测（host/port 由 BLE 读到的设备 IP 决定，默认 192.168.1.1:16868）
    static func join(ssid rawSSID: String, passphrase: String, host: String, port: Int,
                     waitSeconds: Int = 25,
                     completion: @escaping (JoinOutcome) -> Void) {
        let ssid = rawSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ssid.isEmpty else {
            completion(.failed("SSID 为空：先完成 BLE 读热点（或手填）"))
            return
        }
        // 口令形态本地校验，避免 NEHotspotConfiguration 抛不可捕获的异常
        let pass = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pass.isEmpty || (8...63).contains(pass.count) else {
            completion(.needsManual("口令长度 \(pass.count) 位不合法（WPA2 需 8–63 位）：请到 设置→Wi-Fi 手动加入 \(ssid)"))
            return
        }

        // NEHotspotConfiguration 必须在前台主线程调用
        DispatchQueue.main.async {
            let cfg: NEHotspotConfiguration
            if pass.isEmpty {
                cfg = NEHotspotConfiguration(ssid: ssid)
            } else {
                cfg = NEHotspotConfiguration(ssid: ssid, passphrase: pass, isWEP: false)
            }
            cfg.joinOnce = true          // 只连这一次：不残留持久配置，避免后续冲突

            NEHotspotConfigurationManager.shared.apply(cfg) { error in
                if let e = error as NSError? {
                    if e.domain == NEHotspotConfigurationErrorDomain {
                        switch e.code {
                        case NEHotspotConfigurationError.alreadyAssociated.rawValue:
                            probeLoop(host: host, port: port, seconds: waitSeconds, completion: completion)
                            return
                        case NEHotspotConfigurationError.applicationIsNotInForeground.rawValue:
                            cleanup(ssid)
                            completion(.needsManual("系统要求 App 在前台才能加入热点：请保持本 App 在前台，或到 设置→Wi-Fi 手动加入 \(ssid)"))
                            return
                        case NEHotspotConfigurationError.invalidWPAPassphrase.rawValue,
                             NEHotspotConfigurationError.invalidWEPPassphrase.rawValue,
                             NEHotspotConfigurationError.invalidSSID.rawValue:
                            cleanup(ssid)
                            completion(.needsManual("系统拒绝这个 SSID/口令（\(e.localizedDescription)）：请核对读到的 SSID 是否完整（16 字节），或手动加入"))
                            return
                        case NEHotspotConfigurationError.systemDenied.rawValue:
                            cleanup(ssid)
                            completion(.needsManual("系统不允许 App 配置热点（entitlement 未生效）：请到 设置→Wi-Fi 手动加入 \(ssid)"))
                            return
                        default:
                            cleanup(ssid)
                            completion(.failed("加入热点失败：[\(e.code)] \(e.localizedDescription)"))
                            return
                        }
                    }
                    cleanup(ssid)
                    completion(.failed("加入热点失败：\(e.localizedDescription)"))
                    return
                }
                // 回调成功只表示系统接受了配置，不代表已关联或拿到 IP —— 仍要探测
                probeLoop(host: host, port: port, seconds: waitSeconds, completion: completion)
            }
        }
    }

    /// 轮询目标端口；失败时给"蜂窝抢路由/热点未起"的可执行提示
    private static func probeLoop(host: String, port: Int, seconds: Int,
                                  completion: @escaping (JoinOutcome) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let deadline = Date().addingTimeInterval(TimeInterval(seconds))
            var attempts = 0
            while Date() < deadline {
                attempts += 1
                if probe(host: host, port: port, timeout: 1.2) {
                    DispatchQueue.main.async {
                        completion(.joined("已连上热点，\(host):\(port) 可达"))
                    }
                    return
                }
                Thread.sleep(forTimeInterval: 0.8)
            }
            DispatchQueue.main.async {
                completion(.failed("""
                加入热点后 \(seconds) 秒仍连不上 \(host):\(port)（探测 \(attempts) 次）。可能原因：
                ① 仪表热点还没起来（读 SSID 后要等几秒，或仪表不在无线升级态）；
                ② 口令不对（口令是否为空/被截断）；
                ③ iOS 把无互联网热点判为不可用、仍走蜂窝 → 临时关掉蜂窝数据再试；
                ④ 该机型热点是 Wi-Fi Direct GO，系统未能关联 → 到 设置→Wi-Fi 手动加入。
                """))
            }
        }
    }

    private static func cleanup(_ ssid: String) {
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
    }

    /// 手动路径：不调用 NEHotspotConfiguration（侧载安装通常无 entitlement），只轮询目标端口。
    /// 打印开口令提示，并给"到 设置→Wi-Fi 加入 + 回来点检测"的操作口径。
    static func probeAfterManualJoin(host: String, port: Int, ssid: String,
                                     timeoutSeconds: Int = 40,
                                     log: @escaping (String) -> Void,
                                     completion: @escaping (JoinOutcome) -> Void) {
        log("手动模式：本 App 不调用系统热点配置接口（未签名/侧载签名通常没有 hotspotconfiguration entitlement）。"
            + "请到 设置→Wi-Fi 手动加入 \(ssid)，回来后本页会自动检测 \(host):\(port)。")
        DispatchQueue.global(qos: .userInitiated).async {
            if probe(host: host, port: port, timeout: 1.2) {
                DispatchQueue.main.async { completion(.joined("\(host):\(port) 已可达（手动加入生效）")) }
                return
            }
            let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
            while Date() < deadline {
                if probe(host: host, port: port, timeout: 1.0) {
                    DispatchQueue.main.async { completion(.joined("\(host):\(port) 已可达（手动加入生效）")) }
                    return
                }
                Thread.sleep(forTimeInterval: 1.0)
            }
            // 换一个可达判据：连不上 16868 也可能只是仪表还没进升级态，所以再看网关 192.168.1.1
            DispatchQueue.main.async {
                completion(.needsManual("""
                \(timeoutSeconds) 秒内 \(host):\(port) 仍不可达。请确认：
                ① 已手动加入 \(ssid)（设置→Wi-Fi 里要有✓）；
                ② 手机没把无互联网热点判为不可用 → 临时关掉蜂窝数据；
                ③ 仪表是否处于无线升级态（读 SSID 会把它拉进 SoftAP，但要等几秒）。
                连上 Wi-Fi 后再点本按钮一次即可。
                """))
            }
        }
    }

    static func probe(host: String, port: Int, timeout: TimeInterval) -> Bool {
        let s = Sock(host: host, port: port)
        do { try s.connect(timeout: timeout); s.close(); return true } catch { s.close(); return false }
    }

    /// 降级路径：打开系统 Wi-Fi 设置页（私有 URL scheme，侧载可用；App Store 审核会被拒）
    static func openWifiSettings() {
        if let url = URL(string: "App-Prefs:root=WIFI") {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }
}

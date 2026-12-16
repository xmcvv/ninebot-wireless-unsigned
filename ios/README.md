# iOS 端（XcodeGen 工程，Windows 上编不了）

> Swift 源码与 PC 侧 / Android 侧协议同源；帧格式、16868、FTP 三处一致。
> **2026-12-14 复核**：配对与无线连接的多处硬伤已修（详见 `../docs/复核_20261214.md`）。
> 本目录在 Windows 上**没有编译过、没有 IPA、没有真机验证** —— 只做了源码修正 + 真实帧复刻回归。

## 文件

| 文件 | 作用 |
|---|---|
| `project.yml` | XcodeGen 工程定义（iOS 16+，bundle id `com.ninebot.wireless`） |
| `Sources/NinebotWireless/ContentView.swift` | SwiftUI 界面 + AppModel（配对/烧写/备份/日志四页） |
| `Sources/NinebotWireless/BleClient.swift` | CoreBluetooth + NUS + 短帧：收缓冲切帧/校验、身份 `0x5B`、串行读寄存器、写流控 |
| `Sources/NinebotWireless/DeviceNet.swift` | 设备热点 IP 的唯一来源（由 BLE `0xEF` 决定，默认 192.168.1.1） |
| `Sources/NinebotWireless/WifiJoiner.swift` | `NEHotspotConfiguration` 加入热点 + 可达性轮询 + 失败分型 |
| `Sources/NinebotWireless/OtaClient.swift` | 16868：BEGIN(legacy/v3)、自适应 ACK 窗口、VERIFY、RESET(0x0A) |
| `Sources/NinebotWireless/FtpClient.swift` | 29421 迷你 FTP：PASV/LIST/RETR（每文件一条会话） |
| `Sources/NinebotWireless/BackupService.swift` | 16868 持连 + LIST /dev + **白名单**逐节点下载 + manifest.json |
| `Sources/NinebotWireless/Sock.swift` | Darwin socket 阻塞封装（send 失败抛错、recvExact、超时可调） |
| `Sources/NinebotWireless/Info.plist` | 蓝牙/本地网络权限 + 文件共享（备份可在「文件」App 导出） |
| `Sources/NinebotWireless/NinebotWireless.entitlements` | `com.apple.developer.networking.hotspotconfiguration` |
| `_tests/proto_replay.py` | 真实帧样本回归（BLE 切帧/校验/身份偏移、16868 status/window/resume） |

## 构建与安装

```sh
brew install xcodegen
cd ios && xcodegen generate
open NinebotWireless.xcodeproj     # 选自己的 Team，插真机 Run
```

- 没有 Mac：把本目录推到 GitHub，Actions 里手动跑 `ios-unsigned-build`，拿到**未签名 ipa**；
  再用 AltStore / Sideloadly / 自己的证书签名安装。
- 真机签名需要 Apple 开发者 Team；`project.yml` 里 `DEVELOPMENT_TEAM` 留空，填自己的即可。

## 必须知道的四个坑

1. **SSID 必须按 16 字节读**。`0xE3` 只回请求的长度；按 8 字节读会拿到 `DIRECT-X` 这种半个名字，系统必然连不上。
   实测 SSID `DIRECT-XI4JhbFA6` 是 16 字符。口令 `0xEB` 是 8 字节，IP `0xEF` 是 4 字节（小端）。
2. **通知只认 Nordic `6E400003`**。九号自定义服务的 `6E400004/006` 订阅成功但**零回帧**（本项目实测），
   所以"就绪"不能由它们置位，否则会出现"已连接但读不到任何东西"。
3. **NEHotspotConfiguration 权限**：`hotspotconfiguration` 属 Apple 单独审批的 entitlement（上架要申请）。
   侧载签名一般能生效；拿不到就走降级路径——App 会提示「设置→Wi-Fi 手动加入 SSID/口令」，加入后只做可达性探测。
   注意它**必须在前台调用**，口令 8–63 位以外会抛不可捕获异常（已在本地先校验）。
4. **BLE 后台**：本版没开 `bluetooth-central` 后台模式，OTA/备份过程中别切走。

## 与 Android 的差异

| 项 | Android | iOS |
|---|---|---|
| 连热点 | `WifiNetworkSpecifier` + `bindProcessToNetwork` | `NEHotspotConfiguration`（无进程绑定，靠系统路由；蜂窝可能抢路由） |
| 取 IP | `LinkProperties.getLinkAddresses()` | 用 BLE `0xEF` 读到的设备 IP（`DeviceNet.host`） |
| 文件选择 | `ACTION_OPEN_DOCUMENT` | `.fileImporter` |
| 备份落点 | `getExternalFilesDir()/backup_<ts>/` | `Documents/backup_<ts>/`（`UIFileSharingEnabled` 后可在「文件」App 导出） |

## 2026-12-14 本轮修复（仅源码）

| 项 | 修复 |
|---|---|
| 读热点 | SSID 改 16 B（原 8 B 截断 → 热点名错 → 连不上）；三条读改**串行等应答**（原连发 + 单帧解析会粘连错位） |
| 收帧 | 收缓冲 + 按 `len` 切帧 + cksum 验证 + 半帧等待（抗粘包/MTU 分片）；一次回调可产出多帧 |
| 就绪 | 只由 `6E400003` 订阅成功置位；004/006 只记"备用（实测零回帧）"；5 s 未订阅即判不兼容 |
| 写通道 | 按特征属性选有/无应答写；`canSendWriteWithoutResponse` + `peripheralIsReady` 流控（原满缓冲静默丢帧） |
| 配对 | 连上即读 `0x5B`：SN / 代号 / 车型 / 是否已存密码；零回帧时按四层原因报错（含"仪表被认证过只收加密帧 → 重启仪表"） |
| 无线地址 | 新增 `DeviceNet.host`，OTA/备份/探测统一用 BLE 读到的设备 IP（原四处写死 192.168.1.1） |
| 加热点 | 口令长度本地校验、`joinOnce=true`、错误分型、失败清理配置、25 s 轮询 + 四种失败文案 |
| 无线 OTA | BEGIN 可选 legacy(4B)/v3(长度+MD5)；解释 window/resume；自适应 ACK 节奏（逐包制/窗口制都能跑）；VERIFY 后发 **RESET 0x0A**；应答只认 `cmd=0x0B` 且校验 cksum |
| 备份口径 | 明说"仅持连 16868 不会拉起 ftpd"，不再给错误预期 |
| 其它 | `Sock.send` 不再吞掉半帧；连接不再"先 cancel 再立刻 connect"；Info.plist 补文件共享两键 |

## 验证边界（照实说）

- 已做：`_tests/proto_replay.py`（真实帧样本 7 用例全 PASS）、括号/重复 case/旧符号自检、`Info.plist` 解析、`sha256sum` 固件校验。
- 未做：`xcodegen`、`xcodebuild`、真机 BLE/WiFi/FTP/OTA。**不能**把复刻回归说成编译或实机验证。

## v1.3（2026-12-14）：固件库 + 包体检

| 文件 | 作用 |
|---|---|
| `Sources/NinebotWireless/FirmwareLibrary.swift` | 内置固件/主题目录（源：github.com/ampm801031-ux/ninebot-tft-miui-firmware），运行时下载 + SHA-256 校验 + 缓存到 `Documents/FirmwareCache` |
| `Sources/NinebotWireless/PackageInspector.swift` | D2X5 头 / ZIP 中央目录 / `.md5` 配对 / NTM1 主题头解析（只读，不碰设备） |

- 烧写改成**两步确认**（① 准备看体检 → ② 确认才发 BEGIN）；
- 只有 `D2X5 + ZIP` 的 TFT OTA 包允许进 16868，其它格式直接拒绝；
- 主题 `.ntm` 只显示元信息，不做 `0x76` 皮肤写（半写即残、BLE 无法回滚）。

## 在 GitHub 上编出未签名 IPA（Windows 无 Xcode 时的唯一路径）

仓库：<https://github.com/xmcvv/ninebot-wireless-unsigned>（**必须是 public**：本账号的私有仓库用不了
GitHub 托管的 macOS runner，会报 `configuration 'macos-14-arm64-us-default' is not supported`）。
runner 标签要用 **`macos-26`**（`macos-14` 在本账号同样报不支持）。

```bash
gh repo clone xmcvv/ninebot-wireless-unsigned
gh workflow run ios-unsigned-build.yml --ref main
gh run watch            # 或 gh run list
gh run download <RUN_ID> -D dl      # 取 NinebotWireless-unsigned.ipa
```

产出物（真实验证过）：arm64 可执行 + `Payload/` 打包，`CFBundleShortVersionString` 由
`$(MARKETING_VERSION)` 决定（v1.3 = 1.3），`UIFileSharingEnabled` 为 true。

> macOS 托管 runner 有容量排队（本次实测排队 1–15 分钟不定；有一次 15 分钟没抢到直接失败，重跑即可）。

## v1.4（2026-12-15）：内置 MzMAX 固件 + BLE IAP + 主题包

| 文件 | 作用 |
|---|---|
| `Sources/NinebotWireless/BundledFirmware.swift` | 内置 8 件 MzMAX 资产清单 + SHA-256 校验 + Bundle 查找（`Resources/MzMAX`，三档回退） |
| `Sources/NinebotWireless/Flasher.swift` | IAP（DIS `0x01` legacy 4B / TFT `0x23` size+MD5、128B、`responsePackCount` 分窗、`0x09` CRC、`0x0A RESET`）；主题包 `0x76/0x77/0x78/0x8B` |
| `Resources/MzMAX/*.bin,*.ntm` | DIS 原厂/解速/候选、TFT v607 原厂/彩蛋、米系新版/2.5.15、EVA 主题（17 MB，打进 App） |

- 烧写页新增「刷写方式」：WiFi 16868 / BLE IAP；IAP 也走两步确认，目标板由包类型决定（DIS→0x01、TFT→0x23）。
- 主题包上传的 `res_id/res_ver` 必须现场读，界面可手填；`0x78` 校验值为项目工具里的固定 4 字节（未验证）。
